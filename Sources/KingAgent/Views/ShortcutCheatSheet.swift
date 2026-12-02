import SwiftUI

struct ShortcutList: View {
    var body: some View {
        VStack(spacing: 0) {
            ForEach(AppShortcutCatalog.entries) { entry in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(entry.title)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(entry.keys)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                .padding(.vertical, 5)
                .padding(.horizontal, 2)
            }
        }
    }
}

/// ⌘/ 。盖在窗口上，不另开一张会和对话弹窗抢呈现的 sheet。
struct ShortcutCheatSheet: View {
    @ObservedObject private var commands = AppCommandCenter.shared
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.28)
                .ignoresSafeArea()
                .onTapGesture { commands.cheatSheetPresented = false }

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("快捷键")
                        .font(.headline)
                    Spacer()
                    Button {
                        commands.cheatSheetPresented = false
                    } label: {
                        Image(systemName: "xmark")
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .keyboardShortcut(.cancelAction)
                    .help("关闭")
                }
                ShortcutList()
                Text(AppShortcutCatalog.terminalNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(18)
            .frame(width: 440)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(.regularMaterial)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08))
            }
            .shadow(color: .black.opacity(0.18), radius: 24, y: 12)
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .focusable()
            .focused($focused)
        }
        .onAppear { focused = true }
        .onExitCommand { commands.cheatSheetPresented = false }
    }
}
