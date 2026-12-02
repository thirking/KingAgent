import SwiftUI
import AppKit
import SwiftTerm

/// SwiftTerm's macOS view, aliased because this file already defines `TerminalView`.
typealias STTerminalView = SwiftTerm.TerminalView

struct TerminalView: View {
    @ObservedObject var session: SessionController

    var body: some View {
        VStack(spacing: 0) {
            tabStrip
            terminalBody
        }
        .onAppear {
            ensureStarted()
            pruneEmulatorCache()
        }
        .onChange(of: session.terminals.map(\.id)) { _, _ in
            pruneEmulatorCache()
        }
        // The panel can be open while the host is still connecting or while the user
        // switches conversations: start the active terminal once one becomes available.
        .onChange(of: session.status) { _, _ in
            ensureStarted()
        }
        .onChange(of: session.selectedConversationID) { _, _ in
            ensureStarted()
        }
    }

    @ViewBuilder
    private var tabStrip: some View {
        HStack(spacing: 8) {
            // Content-sized when the tabs fit, scrollable once they don't; a plain
            // ScrollView is greedy and would push the + button to the far right even
            // with no tabs at all.
            ViewThatFits(in: .horizontal) {
                tabsRow
                ScrollView(.horizontal, showsIndicators: false) {
                    tabsRow
                }
            }

            Button {
                session.addTerminal()
            } label: {
                Image(systemName: "plus")
                    // Full strip height so the button reaches the top edge and the whole
                    // band is clickable, not just the glyph.
                    .frame(width: 26, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(session.status != .connected)
            .help("新建终端")

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .frame(height: 30)
        .background(.bar)
    }

    private var tabsRow: some View {
        HStack(spacing: 4) {
            ForEach(Array(session.terminals.enumerated()), id: \.element.id) { index, term in
                tabItem(term, index: index)
            }
        }
    }

    private func tabItem(_ term: TerminalSession, index: Int) -> some View {
        let isActive = term.id == session.activeTerminalID
        return HStack(spacing: 4) {
            Text("终端 \(index + 1)")
                .font(.body)
                .foregroundStyle(isActive ? Color.primary : Color.secondary)
                .lineLimit(1)

            Button {
                session.closeTerminal(id: term.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("关闭终端")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(isActive ? Color.primary.opacity(0.10) : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            session.selectTerminal(id: term.id)
        }
    }

    @ViewBuilder
    private var terminalBody: some View {
        if let term = session.activeTerminal {
            // Identity per session: SwiftUI would otherwise reuse the same NSView when
            // switching tabs, which would feed one tab's output into another's screen.
            TerminalEmulator(terminal: term)
                .id(term.id)
                // Same inset as the tab strip, so the first tab's edge lines up with the
                // terminal's content edge instead of the text hugging the panel border.
                .padding(8)
                .background(Color(nsColor: .textBackgroundColor))
        } else {
            ContentUnavailableView(
                "没有终端",
                systemImage: "terminal",
                description: Text(session.status == .connected ? "点上方 + 新建终端会话" : "请先连接主机")
            )
            // Must absorb the leftover height, otherwise the stack shrinks to its
            // content and gets centred, leaving the tab strip floating mid-panel.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func ensureStarted() {
        guard session.status == .connected else { return }
        if session.terminals.isEmpty {
            session.addTerminal()
            return
        }
        if let term = session.activeTerminal, !term.isRunning, !term.hasOutput {
            session.startTerminal(term)
        }
    }

    private func pruneEmulatorCache() {
        TerminalEmulatorStore.shared.prune(keeping: Set(session.terminals.map(\.id)))
    }
}

/// Emulator views outlive tab switches: they are cached per session and re-shown, so
/// each tab keeps its screen contents. The data sink is bound to the cached view (not
/// to the transient SwiftUI coordinator), so output arriving while the panel is
/// collapsed still lands on the right screen.
@MainActor
private final class TerminalEmulatorStore {
    static let shared = TerminalEmulatorStore()

    private var views: [UUID: STTerminalView] = [:]
    private var pending: [UUID: [UInt8]] = [:]
    private var flushScheduled: Set<UUID> = []

    func view(for term: TerminalSession, delegate: TerminalViewDelegate) -> STTerminalView {
        if let existing = views[term.id] {
            existing.terminalDelegate = delegate
            return existing
        }
        let view = AppTerminalView(
            frame: .zero,
            font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        )
        view.nativeForegroundColor = NSColor.textColor
        view.nativeBackgroundColor = NSColor.textBackgroundColor
        view.terminalDelegate = delegate
        views[term.id] = view

        let id = term.id
        term.attachSink({ data in
            TerminalEmulatorStore.shared.enqueue(id: id, data: data)
        }, replay: true)
        return view
    }

    func prune(keeping ids: Set<UUID>) {
        for key in views.keys where !ids.contains(key) {
            views[key] = nil
            pending[key] = nil
            flushScheduled.remove(key)
        }
    }

    private func enqueue(id: UUID, data: Data) {
        pending[id, default: []].append(contentsOf: data)
        guard !flushScheduled.contains(id) else { return }
        flushScheduled.insert(id)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                TerminalEmulatorStore.shared.flush(id: id)
            }
        }
    }

    /// One feed per runloop turn: a command that floods output (cat/ls -R) cannot
    /// monopolise the main thread with one emulator feed per read.
    private func flush(id: UUID) {
        flushScheduled.remove(id)
        guard let view = views[id], let bytes = pending.removeValue(forKey: id), !bytes.isEmpty else { return }
        view.feed(byteArray: bytes[...])
    }
}

/// Real terminal emulator: keeps the remote's colors, cursor addressing and TUI programs.
private struct TerminalEmulator: NSViewRepresentable {
    let terminal: TerminalSession

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> STTerminalView {
        let view = TerminalEmulatorStore.shared.view(for: terminal, delegate: context.coordinator)
        context.coordinator.attach(view: view, terminal: terminal)
        return view
    }

    func updateNSView(_ view: STTerminalView, context: Context) {
        // Re-bind the cached view to the current coordinator (only its delegate changes).
        _ = TerminalEmulatorStore.shared.view(for: terminal, delegate: context.coordinator)
        context.coordinator.attach(view: view, terminal: terminal)
    }

    @MainActor
    final class Coordinator: NSObject, TerminalViewDelegate {
        private weak var terminal: TerminalSession?
        private weak var focusedView: STTerminalView?

        func attach(view: STTerminalView, terminal: TerminalSession) {
            self.terminal = terminal
            // Keystrokes belong to the terminal, not to the chat composer above it.
            // Only for a view the user has not seen yet, so a chat update cannot steal focus.
            if focusedView !== view {
                focusedView = view
                DispatchQueue.main.async { [weak view] in
                    guard let view, let window = view.window else { return }
                    window.makeFirstResponder(view)
                }
            }
        }

        nonisolated func send(source: STTerminalView, data: ArraySlice<UInt8>) {
            MainActor.assumeIsolated {
                terminal?.send(bytes: data)
            }
        }

        nonisolated func sizeChanged(source: STTerminalView, newCols: Int, newRows: Int) {
            MainActor.assumeIsolated {
                terminal?.resize(cols: newCols, rows: newRows)
            }
        }

        nonisolated func setTerminalTitle(source: STTerminalView, title: String) {}

        nonisolated func hostCurrentDirectoryUpdate(source: STTerminalView, directory: String?) {}

        nonisolated func scrolled(source: STTerminalView, position: Double) {}

        nonisolated func rangeChanged(source: STTerminalView, startY: Int, endY: Int) {}
    }
}

/// 带 Command 的键先走窗口的 `performKeyEquivalent`，然后才到菜单。SwiftTerm 1.20 不拦截这些键，
/// 所以菜单会抢走。只有这个视图自己是第一响应者、且远端协商了键盘增强协议时，才把键交给
/// `keyDown` 并拦下菜单。没协商时 Command 组合键本来就不会送进 shell，菜单命令保持可用。
final class AppTerminalView: STTerminalView {
    private static var routing = false

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if Self.routing { return super.performKeyEquivalent(with: event) }
        guard yieldsToTerminal(event) else { return super.performKeyEquivalent(with: event) }
        Self.routing = true
        keyDown(with: event)
        Self.routing = false
        return true
    }

    private func yieldsToTerminal(_ event: NSEvent) -> Bool {
        guard AppCommandShortcuts.matches(event) else { return false }
        guard let responder = window?.firstResponder else { return false }
        let focused = responder === self || (responder as? NSView)?.isDescendant(of: self) == true
        guard focused, let model = terminal, !model.keyboardEnhancementFlags.isEmpty else { return false }
        return true
    }
}
