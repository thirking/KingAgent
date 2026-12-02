import SwiftUI

/// 设置窗口里的通知开关。文案用完成 / 提问 / 出错，和事件一一对应。
struct NotificationSettingsView: View {
    @ObservedObject private var preferences = NotificationPreferences.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("通知")
                .font(.title2.weight(.semibold))
            Text("应用不在前台，或这条对话没有打开时提醒。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 8) {
                Toggle("完成", isOn: $preferences.notifyOnDone)
                Toggle("提问", isOn: $preferences.notifyOnAsk)
                Toggle("出错", isOn: $preferences.notifyOnError)
            }

            Text("未回答的提问会显示在程序坞图标上。开启「提问」时，图标还会跳一下。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(24)
        .frame(width: 380, alignment: .leading)
    }
}
