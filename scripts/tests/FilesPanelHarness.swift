import AppKit
import SwiftUI

/// 只由验收脚本注入，不影响产品视图的布局协商。
struct FilesLayoutProbe: NSViewRepresentable {
    let name: String

    final class Probe: NSView {
        var name = ""
    }

    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        view.name = name
        return view
    }

    func updateNSView(_ nsView: Probe, context: Context) {}
}

@MainActor
enum FilesPanelHarness {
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
            throw NSError(domain: "FilesPanelHarness", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    private static func probe(_ name: String, in view: NSView) -> NSView? {
        if let view = view as? FilesLayoutProbe.Probe, view.name == name { return view }
        return view.subviews.lazy.compactMap { probe(name, in: $0) }.first
    }

    private static func rect(_ name: String, in window: NSWindow) throws -> NSRect {
        guard let content = window.contentView, let view = probe(name, in: content) else {
            throw NSError(domain: "FilesPanelHarness", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "找不到布局探针：\(name)"])
        }
        return view.convert(view.bounds, to: nil)
    }

    private static func click(_ window: NSWindow, at point: NSPoint, count: Int = 1,
                              settle: Duration = .milliseconds(450)) async throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                clickCount: count, pressure: type == .leftMouseDown ? 1 : 0)!
            NSApp.postEvent(event, atStart: false)
        }
        try await Task.sleep(for: settle)
    }

    private static func run() async throws {
        let root = AppRoot.shared
        let session = root.session
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HOME"]!)
            .appendingPathComponent("files-fixture")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("file-0.swift")
        for index in 0..<30 {
            try "// Original \(index)\n".write(to: directory.appendingPathComponent("file-\(index).swift"),
                                            atomically: true, encoding: .utf8)
        }
        let host = HostProfile(name: "Files fixture", host: "invalid.example", user: "fixture",
                               remotePath: directory.path)
        let project = ProjectItem(hostID: host.id, name: "Files fixture", remotePath: directory.path)
        let conversation = ConversationItem(hostID: host.id, projectID: project.id,
                                            title: "文件布局验收", agentKind: .codex)
        root.store.hosts = [host]
        root.store.projects = [project]
        root.store.conversations = [conversation]
        session.selectedHostID = host.id
        session.selectedProjectID = project.id
        session.selectedConversationID = conversation.id
        session.status = .connected
        session.remotePath = directory.path
        session.remoteFS = RemoteFS(ssh: SSHClient(profile: host), profile: host)
        await session.refreshFiles()
        try require(session.files.count == 30, "真实目录列表读取失败")
        try await Task.sleep(for: .milliseconds(500))
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) else {
            throw NSError(domain: "FilesPanelHarness", code: 3)
        }
        window.setContentSize(NSSize(width: 1400, height: 800))
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(300))
        try await click(window, at: NSPoint(x: window.frame.width - 116, y: window.frame.height - 28))
        let filesWindow = window.sheets.first ?? window
        let panel = try rect("panel", in: filesWindow)
        let path = try rect("path", in: filesWindow)
        let list = try rect("list", in: filesWindow)
        print("Geometry: panel=\(panel), path=\(path), list=\(list), window=\(filesWindow.frame.size)")
        try require(filesWindow.frame.height - path.maxY < 120,
                    "路径栏被挤到下方，距窗口顶部 \(filesWindow.frame.height - path.maxY)pt")
        try require(list.height > 300, "文件列表未填满可用高度：\(list.height)pt")
        try require(window.sheets.isEmpty, "远程文件应显示在主窗口右侧栏，而非弹窗")
        try require(abs(panel.maxX - window.frame.width) < 2, "文件栏应贴主窗口右缘")
        try require(panel.width >= 320 && panel.width <= 720, "文件侧栏宽度不合理")
        print("PASS: 文件侧栏贴右，路径栏在顶部，列表铺满剩余高度")

        let row = try rect(file.path, in: window)
        let point = NSPoint(x: row.midX, y: row.midY)
        try await click(window, at: point, settle: .milliseconds(60))
        try await click(window, at: point, count: 2)
        try require(session.selectedFilePath == file.path, "双击文件未打开编辑器")
        try require(session.editorText == "// Original 0\n", "文件原文未载入")
        let editor = try rect("editor", in: window)
        try require(editor.height >= 150 && editor.width >= 300, "编辑区被压缩")
        try await click(window, at: NSPoint(x: editor.midX, y: editor.midY))
        guard let textView = window.firstResponder as? NSTextView, !textView.isFieldEditor else {
            throw NSError(domain: "FilesPanelHarness", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "未聚焦真实文件编辑器"])
        }
        let draft = "// Edited in sidebar\n"
        textView.selectAll(nil)
        textView.insertText(draft, replacementRange: textView.selectedRange())
        try await Task.sleep(for: .milliseconds(120))
        try require(session.editorText == draft, "编辑器未同步草稿")
        let originalFrame = window.frame
        try await click(window, at: NSPoint(x: panel.minX - 116, y: window.frame.height - 28))
        try require(!session.showFilesPanel && window.sheets.isEmpty, "文件按钮无法收起右栏")
        try require(window.frame == originalFrame, "收起右栏不应改变窗口尺寸")
        try await click(window, at: NSPoint(x: window.frame.width - 116, y: window.frame.height - 28))
        try require(session.showFilesPanel && session.editorText == draft, "重新展开丢失未保存草稿")
        let save = try rect("save", in: window)
        try await click(window, at: NSPoint(x: save.midX, y: save.midY))
        try require(session.fileError == nil && session.editorOriginal == draft, "保存未完成")
        try require(try String(contentsOf: file, encoding: .utf8) == draft, "文件内容未写回")
        print("PASS: 双击打开、真实编辑、收起后草稿保留，保存成功写回文件")

        for size in [NSSize(width: 1100, height: 700), NSSize(width: 1600, height: 900)] {
            window.setContentSize(size)
            try await Task.sleep(for: .milliseconds(350))
            let path = try rect("path", in: window)
            let list = try rect("list", in: window)
            let editor = try rect("editor", in: window)
            let panel = try rect("panel", in: window)
            try require(window.frame.height - path.maxY < 120, "缩放后路径栏下移")
            try require(list.height >= 90 && editor.height >= 150, "缩放后列表或编辑器被压缩")
            try require(abs(panel.maxX - window.frame.width) < 2, "缩放后侧栏未贴右")
            try require(editor.minX >= panel.minX && editor.maxX <= panel.maxX + 1,
                        "编辑区超出侧栏边界")
            print("PASS: \(Int(size.width))×\(Int(size.height)) 列表与编辑器均可用")
        }

        let run = SubagentRun(toolUseID: "fixture", name: "测试子代理",
                              subagentType: "test", prompt: "test")
        session.subagents = [run]
        session.openSubagent(id: run.id)
        try await Task.sleep(for: .milliseconds(350))
        try require(session.showSubagentPanel && !session.showFilesPanel, "子代理应切换右栏内容")
        session.toggleFilesPanel()
        try await Task.sleep(for: .milliseconds(350))
        try require(session.showFilesPanel && !session.showSubagentPanel, "文件应切回同一右栏")
        try require(session.editorText == draft, "右栏切换丢失编辑内容")
        try await click(window, at: NSPoint(x: window.frame.width - 24, y: window.frame.height - 28))
        try require(!session.showFilesPanel, "关闭按钮无法收起文件栏")
        print("PASS: 文件与子代理共用右栏，关闭按钮可用")
        try await verifyConversationIsolation(file: file, profile: host, project: project)
    }

    private static func verifyConversationIsolation(file: URL, profile: HostProfile,
                                                     project: ProjectItem) async throws {
        let store = HostStore()
        let first = ConversationItem(hostID: profile.id, projectID: project.id, title: "A", agentKind: .codex)
        let second = ConversationItem(hostID: profile.id, projectID: project.id, title: "B", agentKind: .codex)
        // 暂不提供主机，保留真实 workspace 切换，同时不启动自动连接任务。
        store.hosts = []
        store.projects = [project]
        store.conversations = [first, second]
        let controller = SessionController()
        let ssh = SSHClient(profile: profile)
        let fs = RemoteFS(ssh: ssh, profile: profile)
        let entry = RemoteFileEntry(name: file.lastPathComponent, path: file.path,
                                   isDirectory: false, size: 20, modifiedAt: nil)
        for scenario in ["read", "list", "save", "read-error", "list-error", "save-error"] {
            let operation = scenario.replacingOccurrences(of: "-error", with: "")
            let shouldFail = scenario.hasSuffix("-error")
            controller.selectConversation(id: first.id, store: store)
            controller.remoteFS = fs
            controller.remotePath = shouldFail ? file.path : profile.remotePath
            controller.selectedFilePath = shouldFail ? profile.remotePath : file.path
            controller.editorText = "A saved text"
            controller.showFilesPanel = true
            let expectedRead = try String(contentsOf: file, encoding: .utf8)
            let target = RemoteFileEntry(name: entry.name, path: shouldFail ? profile.remotePath : entry.path,
                                         isDirectory: false, size: 20, modifiedAt: nil)
            await ssh.setLaunchDelay(.milliseconds(200))
            let pending = Task {
                switch operation {
                case "read": await controller.openFile(target)
                case "list": await controller.refreshFiles()
                default: await controller.saveFile()
                }
            }
            try await Task.sleep(for: .milliseconds(60))
            controller.selectConversation(id: second.id, store: store)
            controller.selectedFilePath = "/B.txt"
            controller.editorText = "B unsaved draft"
            controller.editorOriginal = "B original"
            controller.files = []
            await pending.value
            try require(controller.editorText == "B unsaved draft", "\(operation) 迟到结果覆盖了其他对话草稿")
            try require(controller.editorOriginal == "B original", "\(operation) 迟到结果篡改了其他对话保存状态")
            try require(controller.files.isEmpty, "旧目录结果写入了其他对话")
            try require(controller.fileError == nil, "旧操作错误写入了其他对话")
            store.hosts = [profile]
            controller.selectConversation(id: first.id, store: store)
            try require(controller.showFilesPanel, "切回对话后未恢复文件侧栏状态")
            if shouldFail {
                try require(controller.fileError != nil, "后台错误未归还原对话：\(scenario)")
            } else {
                switch operation {
                case "read": try require(controller.editorText == expectedRead, "后台读取结果未归还原对话")
                case "list": try require(controller.files.count == 30, "后台目录结果未归还原对话")
                default: try require(controller.editorOriginal == "A saved text", "后台保存结果未归还原对话")
                }
            }
            controller.selectConversation(id: nil, store: store)
            store.hosts = []
        }
        await ssh.setLaunchDelay(.zero)
        // 保存期间继续编辑：保存成功只能把提交的那份正文标记为已保存。
        controller.selectConversation(id: first.id, store: store)
        controller.remoteFS = fs
        controller.selectedFilePath = file.path
        controller.editorText = "Submitted text"
        await ssh.setLaunchDelay(.milliseconds(200))
        let saving = Task { await controller.saveFile() }
        try await Task.sleep(for: .milliseconds(60))
        controller.editorText = "Newer unsaved text"
        await saving.value
        try require(controller.editorOriginal == "Submitted text", "保存期间的新输入被错误标记为已保存")
        try require(controller.editorText == "Newer unsaved text", "保存覆盖了后续输入")
        print("PASS: 读取、目录刷新与保存的迟到结果不串对话，保存期间的新输入仍标记未保存")
    }
}
