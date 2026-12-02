import AppKit
import SwiftUI

/// 命令菜单和快捷键表共用的一份清单。改快捷键时两边一起改，`AppCommandShortcuts` 也要认同一组键。
enum AppShortcutCatalog {
    struct Entry: Identifiable {
        var id: String
        var title: String
        var keys: String
    }

    static let entries: [Entry] = [
        .init(id: "new", title: "新建对话", keys: "⌘N"),
        .init(id: "switch", title: "快速切换", keys: "⌘K 或 ⌘P"),
        .init(id: "next", title: "下一个对话", keys: "⌘⌥↓ 或 ⌘]"),
        .init(id: "previous", title: "上一个对话", keys: "⌘⌥↑ 或 ⌘["),
        .init(id: "focus", title: "聚焦输入框", keys: "⌘L"),
        .init(id: "stop", title: "停止 Agent", keys: "⌘."),
        .init(id: "sidebar", title: "显示或隐藏侧边栏", keys: "⌃⌘S"),
        .init(id: "files", title: "显示或隐藏远程文件", keys: "⇧⌘E"),
        .init(id: "settings", title: "设置", keys: "⌘,"),
        .init(id: "cheatsheet", title: "快捷键", keys: "⌘/"),
    ]

    /// 终端让键的原因，快捷键表和设置里都写这一句。
    static let terminalNote = "终端获得焦点、且远端启用了键盘增强协议时，这些快捷键会交给终端，避免打断里面的程序。没启用时，Command 组合键本来就不会送进 shell。"
}

/// 本地事件监视器用来认出「这是我们的菜单快捷键」。字符与修饰键和菜单项一致，这样只在终端真要收这些键时才让出。
enum AppCommandShortcuts {
    static func matches(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting(.capsLock)
            .subtracting(.numericPad)
            .subtracting(.function)
            .subtracting(.help)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        switch flags {
        case .command:
            // ⌘, 是系统「设置」。一并认下，键盘增强协议开启时才不会被菜单截走。
            return ["n", "k", "p", "l", ".", ",", "/", "]", "["].contains(key)
        case [.command, .shift]:
            // 部分键盘布局要靠 Shift 才能打出 /。
            return key == "e" || key == "/"
        case [.command, .control]:
            return key == "s"
        case [.command, .option]:
            // 方向键的字符不稳定，用键位。125 下，126 上。
            return event.keyCode == 125 || event.keyCode == 126
        default:
            return false
        }
    }
}

/// 窗口级动作（侧边栏开合、聚焦输入框）不进 `SessionController`：那边是对话工作区，而且正被别的改动同时修改。
@MainActor
final class AppCommandCenter: ObservableObject {
    static let shared = AppCommandCenter()

    @Published var quickSwitcherPresented = false
    @Published var cheatSheetPresented = false
    @Published var sidebarCollapsed = false
    @Published private(set) var sidebarToggleNonce = 0
    @Published private(set) var focusComposerNonce = 0

    func newConversation() {
        guard NSApp.currentEvent?.isARepeat != true else { return }
        let root = AppRoot.shared
        let session = root.session
        guard !session.showNewConversation else { return }
        dismissPalettes()
        let hostID = session.selectedHostID ?? root.store.hosts.first?.id
        let projectID = session.selectedProjectID
        let projectMatchesHost = projectID.flatMap { root.store.project(id: $0)?.hostID } == hostID
        session.openNewConversationSheet(hostID: hostID, projectID: projectMatchesHost ? projectID : nil)
    }

    func selectRelative(_ delta: Int) {
        let root = AppRoot.shared
        let store = root.store
        let ids = orderedConversationIDs(store)
        guard !ids.isEmpty else { return }
        dismissPalettes()
        let index: Int
        if let current = root.session.selectedConversationID, let found = ids.firstIndex(of: current) {
            index = found
        } else {
            index = delta > 0 ? -1 : 0
        }
        let next = (index + delta + ids.count * 4) % ids.count
        let id = ids[next]
        reveal(id, store: store)
        root.session.selectConversation(id: id, store: store)
    }

    func focusComposer() {
        guard NSApp.currentEvent?.isARepeat != true else { return }
        dismissPalettes()
        focusComposerNonce &+= 1
    }

    func stopAgent() {
        let session = AppRoot.shared.session
        guard session.isAgentBusy, !session.isAgentStopping else { return }
        dismissPalettes()
        Task { await session.stopAgent() }
    }

    func toggleSidebar() {
        guard NSApp.currentEvent?.isARepeat != true else { return }
        dismissPalettes()
        sidebarToggleNonce &+= 1
    }

    func toggleFiles() {
        guard NSApp.currentEvent?.isARepeat != true else { return }
        dismissPalettes()
        AppRoot.shared.session.toggleFilesPanel()
    }

    func toggleQuickSwitcher() {
        guard NSApp.currentEvent?.isARepeat != true else { return }
        cheatSheetPresented = false
        quickSwitcherPresented.toggle()
    }

    func toggleCheatSheet() {
        guard NSApp.currentEvent?.isARepeat != true else { return }
        quickSwitcherPresented = false
        cheatSheetPresented.toggle()
    }

    func openSettings() {
        NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
    }

    private func dismissPalettes() {
        quickSwitcherPresented = false
        cheatSheetPresented = false
    }

    /// 与侧边栏同一套顺序：主机列表顺序、项目按名称、对话按更新时间。
    private func orderedConversationIDs(_ store: HostStore) -> [UUID] {
        store.hosts.flatMap { host in
            store.projects(hostID: host.id).flatMap { project in
                store.conversations(projectID: project.id).map(\.id)
            }
        }
    }

    private func reveal(_ id: UUID, store: HostStore) {
        guard let conversation = store.conversation(id: id) else { return }
        store.expandedHostIDs.insert(conversation.hostID)
        store.expandedProjectIDs.insert(conversation.projectID)
    }
}

struct KingAgentCommands: Commands {
    @ObservedObject private var session = AppRoot.shared.session
    @ObservedObject private var commands = AppCommandCenter.shared

    var body: some Commands {
        // 「关于」后面，和系统应用的「检查更新」同一位置。
        CommandGroup(after: .appInfo) {
            Button("检查更新…") {
                UpdateChecker.shared.checkNow()
            }
        }

        // 系统「新建窗口」会再开一个 WindowGroup，但 SessionController 只有一份活动工作区，
        // 两个窗口选中不同对话会互相覆盖。这里改成新建对话，不提供新窗口。
        CommandGroup(replacing: .newItem) {
            Button("新建对话") { commands.newConversation() }
                .keyboardShortcut("n", modifiers: .command)
        }

        CommandMenu("命令") {
            Button("新建对话") { commands.newConversation() }
                .keyboardShortcut("n", modifiers: .command)
            Divider()
            Button("快速切换…") { commands.toggleQuickSwitcher() }
                .keyboardShortcut("k", modifiers: .command)
            Button("快速切换…") { commands.toggleQuickSwitcher() }
                .keyboardShortcut("p", modifiers: .command)
            Divider()
            Button("下一个对话") { commands.selectRelative(1) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            Button("下一个对话") { commands.selectRelative(1) }
                .keyboardShortcut("]", modifiers: .command)
            Button("上一个对话") { commands.selectRelative(-1) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            Button("上一个对话") { commands.selectRelative(-1) }
                .keyboardShortcut("[", modifiers: .command)
            Divider()
            Button("聚焦输入框") { commands.focusComposer() }
                .keyboardShortcut("l", modifiers: .command)
            Button("停止 Agent") { commands.stopAgent() }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(!session.isAgentBusy || session.isAgentStopping)
            Divider()
            Button(commands.sidebarCollapsed ? "显示侧边栏" : "隐藏侧边栏") {
                commands.toggleSidebar()
            }
            .keyboardShortcut("s", modifiers: [.command, .control])
            Button(session.showFilesPanel ? "隐藏远程文件" : "显示远程文件") {
                commands.toggleFiles()
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            Divider()
            Button("设置…") { commands.openSettings() }
            Button("快捷键") { commands.toggleCheatSheet() }
                .keyboardShortcut("/", modifiers: .command)
        }
    }
}
