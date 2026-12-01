import SwiftUI
import AppKit

/// SPM 可执行文件没有 Info.plist，应用名与版本号只能自己维护。
/// `scripts/package_app.sh` 会解析下面两行字面量写入安装包 Info.plist，请保持 `"x.y.z"` 和 `"整数"` 这种写法。
enum AppInfo {
    static let name = "KingAgent"
    static let version = "1.0.0"
    static let build = "1"
    static var versionString: String { "v\(version) (\(build))" }
}

@main
struct KingAgentApp: App {
    init() {
        // SPM 可执行文件默认不是前台 GUI 应用，窗口会“隐身”。
        NSApplication.shared.setActivationPolicy(.regular)
        // swift-run 没有 .app bundle，只能在运行时设 Dock/应用图标。
        if let iconURL = Bundle.module.url(forResource: "AppIcon", withExtension: "png"),
           let icon = NSImage(contentsOf: iconURL) {
            NSApplication.shared.applicationIconImage = icon
        }
    }

    var body: some Scene {
        WindowGroup("KingAgent") {
            ContentView()
                .frame(minWidth: 1100, minHeight: 700)
                .onAppear {
                    NSApp.activate(ignoringOtherApps: true)
                    NSApp.windows.first?.makeKeyAndOrderFront(nil)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
