import SwiftUI

/// 系统设置面板：按 tab 分节，目前只有「渠道管理」。
struct SettingsPanelView: View {
    @ObservedObject var settings: ModelSettingsStore

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("系统设置")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .help("关闭")
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 10)

            Divider()

            // 面板自带外边距（ChannelPanelView 里有 16），这里不再叠一层。
            TabView {
                ChannelPanelView(settings: settings)
                    .tabItem { Label("渠道管理", systemImage: "square.stack.3d.up") }
            }
        }
        .frame(width: 880, height: 600)
    }
}
