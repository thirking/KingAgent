import SwiftUI
import AppKit

/// SPM 可执行文件没有 Info.plist，应用名与版本号只能自己维护。
/// `scripts/package_app.sh` 会解析下面两行字面量写入安装包 Info.plist，请保持 `"x.y.z"` 和 `"整数"` 这种写法。
enum AppInfo {
    static let name = "KingAgent"
    static let version = "1.1.3"
    static let build = "5"
    static var versionString: String { "v\(version) (\(build))" }
}

@main
struct KingAgentApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        AppResources.exitIfVerifyingPackagedResources()
        // SPM 可执行文件默认不是前台 GUI 应用，窗口会“隐身”。
        NSApplication.shared.setActivationPolicy(.regular)
        // swift-run 没有 .app bundle，只能在运行时设 Dock/应用图标。
        if let iconURL = AppResources.bundle.url(forResource: "AppIcon", withExtension: "png"),
           let icon = NSImage(contentsOf: iconURL) {
            NSApplication.shared.applicationIconImage = icon
        }
        // 必须在启动完成前接上，否则点通知把应用拉起来时这次点击会被丢掉。
        // 裸二进制没有 bundle id，install 里面会跳过 UserNotifications。
        AgentNotifier.shared.install { id in
            NSApp.activate(ignoringOtherApps: true)
            let root = AppRoot.shared
            root.session.selectConversation(id: id, store: root.store)
            if let conversation = root.store.conversation(id: id) {
                root.store.expandedHostIDs.insert(conversation.hostID)
                root.store.expandedProjectIDs.insert(conversation.projectID)
            }
            NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                AppRoot.shared.store.flushPendingSave()
            }
        }
    }

    var body: some Scene {
        WindowGroup("KingAgent") {
            KingAgentRoot()
        }
        .windowStyle(.hiddenTitleBar)
        .commands { KingAgentCommands() }

        Settings {
            SettingsView()
        }
    }
}

private struct KingAgentRoot: View {
    @ObservedObject private var updates = UpdateChecker.shared

    var body: some View {
        ContentView()
            .frame(minWidth: 1100, minHeight: 700)
            .onAppear {
                NSApp.activate(ignoringOtherApps: true)
                NSApp.windows.first?.makeKeyAndOrderFront(nil)
                updates.startBackgroundChecks()
            }
            .sheet(isPresented: $updates.presentSheet) {
                UpdateSheet(checker: updates)
            }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var finishingTermination = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if finishingTermination {
            return .terminateLater
        }
        let session = AppRoot.shared.session
        if session.hasRunningAgents {
            let alert = NSAlert()
            alert.messageText = "有 Agent 正在运行"
            alert.informativeText = "退出会停止这些远端 Agent，避免下次启动恢复会话时两个进程抢同一个会话。"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "停止并退出")
            alert.addButton(withTitle: "取消")
            if alert.buttons.count > 1 {
                alert.buttons[1].keyEquivalent = "\u{1b}"
            }
            if alert.runModal() != .alertFirstButtonReturn {
                return .terminateCancel
            }
        }
        finishingTermination = true
        Task { @MainActor in
            await session.shutdownForTermination()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
