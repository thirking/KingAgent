import SwiftUI
import AppKit

@main
struct KingAgentApp: App {
    init() {
        // SPM 可执行文件默认不是前台 GUI 应用，窗口会“隐身”。
        NSApplication.shared.setActivationPolicy(.regular)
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
