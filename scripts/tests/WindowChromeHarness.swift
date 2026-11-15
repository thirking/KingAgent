import AppKit
import SwiftUI

/// 编译时注入真实 App 的 task；不连接远端、不访问实际用户数据。
@MainActor
enum WindowChromeHarness {
    static func verify() async {
        do {
            try await run()
            exit(0)
        } catch {
            fputs("FAIL: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition {
            throw NSError(domain: "WindowChromeHarness", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    private static func click(_ window: NSWindow, at point: NSPoint, count: Int = 1) async throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: count,
                clickCount: count, pressure: type == .leftMouseDown ? 1 : 0)!
            NSApp.postEvent(event, atStart: false)
        }
        try await Task.sleep(for: .milliseconds(80))
    }

    private static func doubleClick(_ window: NSWindow, at point: NSPoint) async throws {
        try await click(window, at: point)
        try await click(window, at: point, count: 2)
        try await Task.sleep(for: .milliseconds(350))
    }

    private static func run() async throws {
        UserDefaults.standard.set("Maximize", forKey: "AppleActionOnDoubleClick")
        defer { UserDefaults.standard.removeObject(forKey: "AppleActionOnDoubleClick") }
        let root = AppRoot.shared
        let host = HostProfile(name: "UI fixture", host: "invalid.example", user: "fixture")
        let project = ProjectItem(hostID: host.id, name: "UI fixture", remotePath: "~")
        let conversation = ConversationItem(hostID: host.id, projectID: project.id,
                                            title: "标题栏验收", agentKind: .codex)
        root.store.hosts = [host]
        root.store.projects = [project]
        root.store.conversations = [conversation]
        // 只展示工作区，不触发 selectConversation 的 SSH 连接。
        root.session.selectedHostID = host.id
        root.session.selectedProjectID = project.id
        root.session.selectedConversationID = conversation.id
        try await Task.sleep(for: .milliseconds(500))
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }),
              let screen = window.screen else {
            throw NSError(domain: "WindowChromeHarness", code: 2)
        }
        let available = screen.visibleFrame
        let initial = NSRect(x: available.minX + 30, y: available.minY + 30,
                             width: 1100, height: 740)
        try require(available.width > initial.width + 60 && available.height > initial.height + 60,
                    "测试前置条件：屏幕需大于初始窗口")
        window.setFrame(initial, display: true)
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(300))
        let original = window.frame
        // 顶栏右侧按钮前、标题下方的空白带，避开可编辑标题。
        func headerPoint() -> NSPoint {
            NSPoint(x: window.frame.width - 200, y: window.frame.height - 44)
        }
        print("Window style: \(window.styleMask.rawValue), initial: \(original)")
        try await click(window, at: headerPoint())
        try require(window.frame == original, "标题栏单击不应改变窗口尺寸")
        try await doubleClick(window, at: headerPoint())
        print("After double click: \(window.frame)")
        try require(window.frame.size != original.size, "双击标题栏未放大窗口")
        try require(!window.styleMask.contains(.fullScreen), "放大窗口不应进入独立桌面全屏")
        try await doubleClick(window, at: headerPoint())
        try require(window.frame == original, "再次双击应还原窗口")
        print("PASS: 真实隐藏标题栏窗口双击放大并还原，单击不改变尺寸")

        try await doubleClick(window, at: NSPoint(x: window.frame.width - 200, y: window.frame.height - 12))
        try require(window.frame.size != original.size, "顶栏上沿双击也应放大")
        try await doubleClick(window, at: NSPoint(x: window.frame.width - 200, y: window.frame.height - 12))
        try require(window.frame == original, "顶栏上沿双击应还原")
        print("PASS: 顶栏上沿双击放大并还原")

        try await doubleClick(window, at: NSPoint(x: 200, y: window.frame.height - 12))
        try require(window.frame.size != original.size, "侧栏上方标题栏双击也应放大")
        try await doubleClick(window, at: NSPoint(x: 200, y: window.frame.height - 12))
        try require(window.frame == original, "侧栏上方标题栏双击应还原")
        print("PASS: 侧栏上方系统标题栏双击放大并还原")

        try await doubleClick(window, at: NSPoint(x: window.frame.width - 200, y: window.frame.height / 2))
        try require(window.frame == original, "正文双击不应放大窗口")
        UserDefaults.standard.set("None", forKey: "AppleActionOnDoubleClick")
        try await doubleClick(window, at: headerPoint())
        try require(window.frame == original, "双击行为应尊重系统不执行操作设置")
        UserDefaults.standard.set("Maximize", forKey: "AppleActionOnDoubleClick")
        print("PASS: 正文双击不触发放大，尊重系统双击偏好")

        try await click(window, at: NSPoint(x: window.frame.width - 116, y: window.frame.height - 28))
        try await Task.sleep(for: .milliseconds(350))
        guard let sheet = window.sheets.first else {
            throw NSError(domain: "WindowChromeHarness", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "文件按钮被顶栏窗口操作拦截"])
        }
        try require(window.frame == original, "文件按钮不应触发窗口放大")
        if let view = sheet.contentView {
            let done = view.convert(NSPoint(x: view.bounds.width - 42,
                y: view.isFlipped ? 26 : view.bounds.height - 26), to: nil)
            try await click(sheet, at: done)
        }
        try await Task.sleep(for: .milliseconds(250))
        try require(window.sheets.isEmpty, "文件弹窗应能关闭")
        print("PASS: 顶栏文件按钮正常打开和关闭弹窗")

        let titlePoint = NSPoint(x: 340, y: window.frame.height - 19)
        try await click(window, at: titlePoint)
        try await Task.sleep(for: .milliseconds(200))
        try require((window.firstResponder as? NSTextView)?.isFieldEditor == true,
                    "单击标题应进入编辑")
        try await doubleClick(window, at: titlePoint)
        try require(window.frame == original, "编辑框内双击不应放大窗口")
        let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
        NSApp.postEvent(escape, atStart: false)
        try await Task.sleep(for: .milliseconds(200))
        print("PASS: 标题可编辑，编辑框内双击不触发放大")

        root.session.selectedConversationID = nil
        root.session.selectedHostID = nil
        try await Task.sleep(for: .milliseconds(250))
        try await doubleClick(window, at: headerPoint())
        try require(window.frame.size != original.size, "未选择对话时也应能双击放大")
        try await doubleClick(window, at: headerPoint())
        try require(window.frame == original, "空白工作区应能双击还原")
        print("PASS: 未选择对话时双击放大并还原")
        window.close()
    }
}
