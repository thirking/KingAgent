import SwiftUI

struct SettingsView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(AppInfo.name)
                    .font(.title2.weight(.semibold))
                Text(AppInfo.versionString)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Text("菜单「命令」里是同一组快捷键。")
                .font(.callout)
                .foregroundStyle(.secondary)
            ShortcutList()
            Text(AppShortcutCatalog.terminalNote)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            NotificationSettingsView()
        }
        .padding(20)
        .frame(width: 440, alignment: .topLeading)
    }
}
