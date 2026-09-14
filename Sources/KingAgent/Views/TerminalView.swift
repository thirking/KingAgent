import SwiftUI
import Combine

@MainActor
final class TerminalUIState: ObservableObject {
    @Published var input: String = ""
}

struct TerminalView: View {
    @ObservedObject var session: SessionController
    let host: HostProfile
    @ObservedObject private var ui = TerminalUIState()

    private var term: TerminalSession? { session.terminal }

    var body: some View {
        VStack(spacing: 0) {
            header
            terminalBody
            Divider()
            composer
        }
        .onAppear {
            if session.status == .connected, let term, !term.isRunning, term.output.isEmpty {
                term.start()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if let term {
                TerminalChrome(session: session, term: term)
            } else {
                Text(session.status == .connected ? "终端未初始化" : "请先连接主机")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text("SSH PTY · \(host.displayTarget)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(8)
        .background(.bar)
    }

    private var terminalBody: some View {
        GeometryReader { geo in
            TerminalScroll(term: term)
                .onAppear {
                    let cols = max(40, Int(geo.size.width / 8))
                    let rows = max(10, Int(geo.size.height / 16))
                    term?.resize(cols: cols, rows: rows)
                }
                .onChange(of: geo.size) { _, size in
                    let cols = max(40, Int(size.width / 8))
                    let rows = max(10, Int(size.height / 16))
                    term?.resize(cols: cols, rows: rows)
                }
        }
    }

    private var composer: some View {
        HStack(spacing: 8) {
            TextField("输入命令，回车发送", text: $ui.input)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .disabled(term?.isRunning != true)
                .onSubmit { send() }
            Button("发送") { send() }
                .disabled(term?.isRunning != true || ui.input.isEmpty)
        }
        .padding(10)
        .background(.bar)
    }

    private func send() {
        guard let term, term.isRunning else { return }
        term.send(ui.input + "\n")
        ui.input = ""
    }
}

private struct TerminalScroll: View {
    let term: TerminalSession?

    var body: some View {
        if let term {
            LiveTerminalScroll(term: term)
        } else {
            Color.clear
        }
    }
}

private struct LiveTerminalScroll: View {
    @ObservedObject var term: TerminalSession

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(ANSI.strip(term.output))
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(10)
                    .id("term-end")
            }
            .background(Color(nsColor: .textBackgroundColor).opacity(0.96))
            .foregroundStyle(Color.primary)
            .onChange(of: term.output) { _, _ in
                proxy.scrollTo("term-end", anchor: .bottom)
            }
        }
    }
}

private struct TerminalChrome: View {
    @ObservedObject var session: SessionController
    @ObservedObject var term: TerminalSession

    var body: some View {
        HStack(spacing: 8) {
            if term.isRunning {
                Button("断开") { term.stop() }
                Button("Ctrl+C") { term.sendControl("c") }
                    .buttonStyle(.borderless)
                Button("Ctrl+D") { term.sendControl("d") }
                    .buttonStyle(.borderless)
            } else {
                Button("打开终端") { term.start() }
                    .keyboardShortcut(.defaultAction)
            }
            if !term.isRunning, let err = term.lastError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }
}
