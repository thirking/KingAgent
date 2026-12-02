import SwiftUI
import AppKit
import Combine

enum ConnectionStatus: Equatable {
    case idle
    case connecting
    case connected
    case failed(String)

    var label: String {
        switch self {
        case .idle: return "未连接"
        case .connecting: return "连接中…"
        case .connected: return "已连接"
        case .failed(let m): return "失败: \(m)"
        }
    }
}

/// 进行中回合的思考正文。单独观察，这样每个思考片段只刷新那一行，
/// 时间线仍按消息判等，历史行不会跟着思考流重绘。
@MainActor
final class LiveThinkingSource: ObservableObject {
    @Published var text: String = ""
}

/// Per-conversation workspace kept across sidebar switches.
struct ConversationWorkspace {
    var hostID: UUID
    var projectID: UUID
    var bridge: AgentBridge? = nil
    var remoteFS: RemoteFS? = nil
    var terminals: [TerminalSession] = []
    var activeTerminalID: UUID? = nil
    var status: ConnectionStatus = .idle
    var chatMessages: [ChatMessage] = []
    var composerText: String = ""
    var composerImages: [AttachedImage] = []
    var isAgentBusy = false
    var isAgentStopping = false
    var bridgeIsStarted = false
    var remoteSlashCommandNames: [String] = []
    var remotePath: String = "~"
    var files: [RemoteFileEntry] = []
    var selectedFilePath: String? = nil
    var editorText: String = ""
    var editorOriginal: String = ""
    var fileError: String? = nil
    var agentKind: AgentKind = .claude
    var streamBuffer: ChatMessage? = nil
    /// 本轮处理的开始时刻；切走再切回时「已处理 Ns」不该从头计时。
    var turnStartedAt: Date? = nil
    var contextUsage: ContextUsage? = nil
    var subagents: [SubagentRun] = []
    var openSubagentID: UUID? = nil
    var showSubagentPanel = false
    var showFilesPanel = false
    /// 远端项目目录的 git 状态；nil 表示这次对话还没查过。
    var gitState: RemoteGitState? = nil
    /// 分支菜单读到的分支列表。跟着 workspace 走，切回对话时不重拉。
    var branches: [RemoteBranch] = []
    /// Agent 最近一次 `TodoWrite` 下发的清单；空表示这个 Agent 不报任务列表。
    var todos: [TodoItem] = []
    /// 等待用户处理的提问和审批。按到达顺序显示，只在本次进程运行期间有效。
    var pendingPrompts: [PendingAgentPrompt] = []
    /// Grok 会话摘要：**最新那一份**的快照。它同时也是 `chatMessages` 末尾的一条消息
    /// （`ChatMessage.isRecap`），这里保留字段是为了两件消息本身说不清的事——
    /// `scheduleRecapIfStale` 判断摘要是否落后于对话，以及界面上的「正在生成摘要」。
    /// 用户切回对话时看它快速回忆上下文，所以跨会话要留着。
    var recap: String? = nil
    var recapUpdatedAt: Date? = nil
    /// 这一轮最新一段思考。界面只在回合进行中拿它画「思考中…」，结束后不再展示；
    /// 字符串留到下一次发送，切走再切回时未完成的一轮还能接上。
    var liveThinking: String = ""
    /// 用户已经要求停止。迟到的工具事件不能把回合重新标成运行中。
    var turnDismissed = false
}

@MainActor
final class SessionController: ObservableObject {
    @Published var selectedHostID: UUID?
    @Published var selectedProjectID: UUID?
    @Published var selectedConversationID: UUID?
    @Published var status: ConnectionStatus = .idle
    /// 对话准备包括 SSH 连接、读取文件和 Git 状态以及启动 Claude。
    /// 复用 SSH 连接时也可能需要准备工作区。
    @Published private(set) var isPreparingConversation = false

    /// Sidebar host row hover (status dot ↔ menu swap)
    @Published var hoveredHostID: UUID?
    /// Sidebar project row hover (+ and menu)
    @Published var hoveredProjectID: UUID?

    @Published var ssh: SSHClient?
    @Published var bridge: AgentBridge?
    @Published var remoteFS: RemoteFS?

    @Published var chatMessages: [ChatMessage] = []
    @Published var composerText: String = ""
    @Published var composerImages: [AttachedImage] = []
    @Published var isAgentBusy = false {
        didSet { mirrorBusyState() }
    }
    @Published private(set) var isAgentStopping = false
    /// 用户点了停止。在下一次发送之前，迟到事件不能把回合重新打开。
    private var turnDismissed = false

    /// 停止按钮是否该出现。忙标志被提前清掉、但工具还在跑时也要能停。
    var canStopAgent: Bool {
        if isAgentStopping { return false }
        if isAgentBusy { return true }
        if turnDismissed { return false }
        return chatMessages.contains { message in
            message.toolCalls.contains(where: \.isRunning) || message.subagent?.status == .running
        }
    }
    /// Slash command names reported by the remote Claude `system/init` payload.
    @Published var remoteSlashCommandNames: [String] = []
    /// 思考流的观察对象，和 `liveThinking` 同步。进行中的回合订它，而不是订整份会话。
    let liveThinkingSource = LiveThinkingSource()
    /// 这一轮最新一段思考。回合结束后界面不再画它，字符串留到下一次发送，
    /// 切对话时靠它把未完成的一轮接回去。
    @Published var liveThinking: String = "" {
        didSet {
            guard liveThinkingSource.text != liveThinking else { return }
            liveThinkingSource.text = liveThinking
        }
    }

    @Published var remotePath: String = "~"
    @Published var files: [RemoteFileEntry] = []
    @Published var selectedFilePath: String?
    @Published var editorText: String = ""
    @Published var editorOriginal: String = ""
    @Published var fileError: String?

    /// Context-window fill for the active conversation; nil until Claude reports a `result`.
    @Published var contextUsage: ContextUsage?
    /// Subagents (Claude `Task` calls) of the active conversation, transcripts included.
    @Published var subagents: [SubagentRun] = []
    /// The subagent shown in the right-hand inspector; nil means nothing to show.
    @Published var openSubagentID: UUID?
    @Published var showSubagentPanel = false
    @Published var showFilesPanel = false
    /// 远端项目目录的 git 状态；nil 表示还没查过（面板据此决定显示「读取中」还是内容）。
    @Published var gitState: RemoteGitState?
    /// 分支菜单的分支列表。读失败时为空数组，菜单里显示空态而不是错误——分支读不到
    /// 通常意味着仓库异常，此时 `gitState` 已经给出了原因。
    @Published var branches: [RemoteBranch] = []
    /// 正在切换 / 新建分支。瞬态，不进 workspace。
    @Published var branchActionInFlight = false
    /// 分支切换失败的原因，显示在菜单里。
    @Published var branchError: String?
    /// Agent 最近一次 `TodoWrite` 下发的清单。
    @Published var todos: [TodoItem] = []
    /// 等待用户处理的提问和工具审批。
    @Published var pendingPrompts: [PendingAgentPrompt] = []
    /// Grok 会话摘要**最新那一份**的快照。正文本身同时是 `chatMessages` 里的一条消息
    /// （`ChatMessage.isRecap`）；这里留一份是为了消息说不清的判断：该不该重新生成
    /// （`scheduleRecapIfStale`）和界面上的「正在生成摘要」。
    @Published var recap: String? = nil
    @Published var recapUpdatedAt: Date? = nil
    /// 已发起请求、等远端把摘要发回来。
    @Published var recapIsPending = false
    /// 每次请求自增。超时任务据此判断「我等的还是不是最新那次」——用户手动重发后，
    /// 上一次的超时不该把新一次的等待状态清掉。
    private var recapRequestGeneration = 0

    /// 面板上正在问的那一个。
    var pendingAsk: PendingAsk? {
        if case .question(let ask) = pendingPrompts.first { return ask }
        return nil
    }
    /// 提交 / 推送进行中，面板据此禁用按钮。瞬态，不进 workspace——操作是几秒钟的事。
    @Published var gitActionInFlight = false
    /// 上一次界面事件触发的 git 刷新时刻，见 `refreshGitThrottled()`。
    private var lastGitRefreshAt: ContinuousClock.Instant?
    /// 正在读远端 git 状态。挡住同时到达的重复请求，避免同一帧里问两趟。
    private var gitRefreshInFlight = false
    /// 界面事件触发刷新的最小间隔。切对话、面板开合都很快，比这更密的读取只会白跑 SSH。
    private static let gitRefreshMinInterval: Duration = .seconds(10)
    /// app 回到前台、系统唤醒、传输失败，见 `startObservingAppActivation()`。
    private var appActivationObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var transportObserver: NSObjectProtocol?
    /// 把休眠唤醒和紧随其后的激活合成一次探测。
    private var connectionRecoveryRunning = false
    private var connectionRecoveryQueued = false
    /// 同一台主机上重叠的探测 / 重连共用一个任务，避免把活着的会话拆掉两次。
    private var hostRecovery: [UUID: Task<Bool, Never>] = [:]
    /// 正在替换 ControlMaster。这期间命令失败是重连自己造成的，不能再触发一轮。
    private var reconnectingHostIDs: Set<UUID> = []
    /// 未选中的主机也会失败。只看当前对话的 `status` 时，侧边栏会把它们画成灰色。
    private var hostFailure: [UUID: String] = [:]
    @Published private(set) var failedHostIDs: Set<UUID> = []
    /// `Set.insert` 不会触发 `@Published`。连接状态变化时递增，侧边栏才会重画。
    @Published private var hostLinkRevision = 0

    var openSubagent: SubagentRun? {
        guard let openSubagentID else { return nil }
        return subagents.first { $0.id == openSubagentID }
    }

    func openSubagent(id: UUID) {
        guard subagents.contains(where: { $0.id == id }) else { return }
        openSubagentID = id
        showFilesPanel = false
        showSubagentPanel = true
        saveWorkspaceIfNeeded()
    }

    func closeSubagentPanel() {
        showSubagentPanel = false
        saveWorkspaceIfNeeded()
    }

    func toggleFilesPanel() {
        showFilesPanel.toggle()
        if showFilesPanel { showSubagentPanel = false }
        saveWorkspaceIfNeeded()
    }

    /// Open terminal sessions for the active conversation, one per tab.
    @Published var terminals: [TerminalSession] = []
    @Published var activeTerminalID: UUID?

    var activeTerminal: TerminalSession? {
        terminals.first { $0.id == activeTerminalID }
    }

    // Sheets
    @Published var showNewConversation = false
    @Published var showRenameConversation = false
    @Published var renamingConversationID: UUID?
    @Published var renameConversationTitle = ""
    @Published var newConversationHostID: UUID?
    @Published var newConversationProjectPath: String = ""
    @Published var newConversationProjectName: String = ""
    @Published var newConversationUseExistingProject = true
    @Published var newConversationSelectedProjectID: UUID?
    /// Opened from a project row: host and project are already decided, so the sheet
    /// only asks which agent to run.
    @Published var newConversationProjectFixed = false

    private var streamBuffer: ChatMessage?
    private var bridgeIsStarted = false
    private var agentKind: AgentKind = .claude
    var chatAgentKind: AgentKind { agentKind }
    var chatModelID: String? {
        let id = selectedConversationID.flatMap { store?.conversation(id: $0)?.modelID }
        return agentKind == .claude && id == "default" ? nil : id
    }
    var chatModelNeedsSelection: Bool {
        selectedConversationID.flatMap { store?.conversation(id: $0)?.magpieModelID } != nil
    }
    var chatThinkingEffort: ThinkingEffort? {
        selectedConversationID.flatMap { store?.conversation(id: $0)?.thinkingEffort }
    }

    var chatPermissionMode: AgentPermissionMode {
        selectedConversationID.flatMap { store?.conversation(id: $0)?.effectivePermissionMode } ?? .fullAccess
    }

    func selectPermissionMode(_ mode: AgentPermissionMode, for conversationID: UUID) {
        guard selectedConversationID == conversationID,
              let store, var conversation = store.conversation(id: conversationID),
              conversation.effectivePermissionMode != mode else { return }
        objectWillChange.send()
        conversation.permissionMode = mode
        store.updateConversation(conversation, immediate: true)
    }

    func selectChatModel(_ modelID: String?, for conversationID: UUID) {
        guard selectedConversationID == conversationID, !isAgentBusy, !isAgentStopping,
              let store, var conversation = store.conversation(id: conversationID),
              modelID.map(AgentKind.isValidModelID) != false else { return }
        // Claude otherwise keeps the model saved in a resumed session.
        let explicitReset = modelID == nil && conversation.agentKind == .claude
            && (conversation.modelID != nil || conversation.magpieModelID != nil)
        let storedID = explicitReset ? "default" : modelID
        guard conversation.modelID != storedID || conversation.magpieModelID != nil else { return }
        objectWillChange.send()
        conversation.modelID = storedID
        conversation.magpieModelID = nil
        conversation.thinkingEffort = nil
        store.updateConversation(conversation)
    }

    func selectThinkingEffort(_ effort: ThinkingEffort?, for conversationID: UUID) {
        guard selectedConversationID == conversationID, !isAgentBusy, !isAgentStopping,
              effort?.isSupported(by: agentKind) != false,
              let store, var conversation = store.conversation(id: conversationID),
              conversation.thinkingEffort != effort else { return }
        objectWillChange.send()
        conversation.thinkingEffort = effort
        store.updateConversation(conversation)
    }
    /// 当前这一轮处理的开始时刻。`streamBuffer` 会在回合中途被替换、落后台又重建，
    /// 不能靠它携带计时起点，所以单独存一份；回合结束时按它给首条消息打上完成时刻。
    private var turnStartedAt: Date?
    /// After a failed `/compact`, the next assistant line often repeats the same reason — skip it.
    private var suppressNextAssistantContaining: String?
    /// The single in-flight `/compact` tip, updated in place as the turn progresses.
    private var compactTipID: UUID?
    /// Streaming fires 30–80 events/s, and persisting each one re-encoded the whole
    /// conversation tree. Coalesce to at most one write per interval.
    private var persistFlushTask: Task<Void, Never>?
    private var pendingPersistConversationID: UUID?
    private var lastPersistAt: ContinuousClock.Instant?
    /// 最近一条 Claude transcript entry 的 uuid。发下一条用户消息时把它记成那条消息的
    /// 对话回退锚点——「回到这条消息之前」就是截断到这里。会话换进程后重新累积。
    private var lastClaudeEntryUUID: String?
    /// 「回到此处（含对话）」下一次拉起进程时要带的截断锚点，一次性。
    private var pendingResumeAnchor: String?
    private static let persistMinInterval: Duration = .milliseconds(500)
    private var workspaces: [UUID: ConversationWorkspace] = [:]
    private var hostSSH: [UUID: SSHClient] = [:]
    private var sendTasks: [UUID: (id: UUID, task: Task<Void, Never>)] = [:]
    private var connectingHostIDs: Set<UUID> = []
    /// Published mirror of hostSSH keys so sidebar status refreshes without a workspace change.
    @Published private(set) var connectedHostIDs: Set<UUID> = []
    /// Conversations with a running agent turn, including ones the user has switched away from.
    /// `isAgentBusy` only describes the active conversation, so this is what the sidebar reads.
    @Published private(set) var busyConversationIDs: Set<UUID> = []
    /// 用户没在看的对话上，完成 / 出错留下的标记。提问不写在这里：切走之后侧边栏直接看
    /// 各工作区还在等的 `pendingPrompts`，避免「人看着的时候来的问题」切走后丢标记。
    @Published private var conversationAttention: [UUID: ConversationAttention] = [:]
    private var activeConversationID: UUID?
    private weak var store: HostStore?
    /// 「准备好」的唯一发放口。`ensureConnected` 可能被从别处重复调用（切回对话、发送前），
    /// 只有最近一次 `beginPreparing` 拿到的那张票才算数——旧任务收尾时不能把新一轮的
    /// loading 抹掉。
    private var prepareToken = 0

    /// 打开对话的瞬间就把 loading 打上，不等 `ensureConnected` 开始跑；后者要等到跨越
    /// actor 边界才执行，中间那几帧足够让输入框先「亮」一下。
    private func beginPreparing() -> Int {
        prepareToken += 1
        isPreparingConversation = true
        return prepareToken
    }

    private func finishPreparing(token: Int) {
        guard token == prepareToken else { return }
        isPreparingConversation = false
    }

    // MARK: - Conversation selection

    func bind(store: HostStore) {
        self.store = store
    }

    /// 回到前台、系统从睡眠唤醒时先确认 SSH 还活着，再重读远端 git。
    ///
    /// `ServerAliveInterval` 在睡眠期间不走，ControlMaster 进程和 `isConnected` 都会留下来，
    /// 界面就一直绿着。探测在确认链路还通时什么都不拆——正在跑的 Agent 会话继续用原来的通道。
    ///
    /// 用 app 级激活而不是窗口 key 通知：这里只有一个窗口（`CommandGroup` 去掉了新建窗口），
    /// 窗口切换与 app 激活是同一件事，挂两个钩子只会重复触发。唤醒通知走
    /// `NSWorkspace` 自己的通知中心，挂在默认中心上收不到。
    ///
    /// 唤醒和激活常常接连到来，合成一次探测。git 刷新仍走 `refreshGitThrottled()`，
    /// 并且只在这条链路确认还连着之后才跑，避免对一条已经死掉的连接再打一枪。
    func startObservingAppActivation() {
        guard appActivationObserver == nil else { return }
        appActivationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // 回到前台时，眼前这条对话的横幅可以收掉。别的对话还没看，标记留着。
                if let id = self.selectedConversationID {
                    self.dropAttention(id)
                }
                self.scheduleConnectionRecovery()
            }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleConnectionRecovery()
            }
        }
        transportObserver = NotificationCenter.default.addObserver(
            forName: SSHLinkNotification.name,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let hostID = (note.userInfo?[SSHLinkNotification.hostID] as? String).flatMap(UUID.init(uuidString:))
            let reason = note.userInfo?[SSHLinkNotification.reason] as? String ?? "连接已断开"
            Task { @MainActor [weak self] in
                guard let self, let hostID else { return }
                await self.handleTransportFailure(hostID: hostID, reason: reason)
            }
        }
    }

    private func scheduleConnectionRecovery() {
        if connectionRecoveryRunning {
            connectionRecoveryQueued = true
            return
        }
        connectionRecoveryRunning = true
        Task { @MainActor in
            // 合盖唤醒后系统会立刻再发一次激活，两次叠在一起只探一次。
            try? await Task.sleep(for: .milliseconds(300))
            repeat {
                self.connectionRecoveryQueued = false
                await self.recoverCachedHosts()
            } while self.connectionRecoveryQueued
            self.connectionRecoveryRunning = false
            if let hid = self.selectedHostID, self.connectedHostIDs.contains(hid) {
                await self.refreshGitThrottled()
            }
        }
    }

    private func recoverCachedHosts() async {
        // 快照再等：探测会挂起，循环里不能拿着字典本身往下走。
        let ids = Array(hostSSH.keys)
        for id in ids where connectedHostIDs.contains(id) || failedHostIDs.contains(id) {
            _ = await recoverHost(id, userInitiated: false)
        }
    }

    /// 命令在传输层失败。重连进行中的失败是替换 master 的副作用，不能再开一轮。
    private func handleTransportFailure(hostID: UUID, reason: String) async {
        guard hostSSH[hostID] != nil, !reconnectingHostIDs.contains(hostID) else { return }
        markHostLinkFailed(hostID, reason: reason)
        _ = await recoverHost(hostID, userInitiated: false)
    }

    /// 侧边栏「重新连接」和顶栏按钮。主机还没有客户端时先建一个，再走和自动重连相同的探测。
    func reconnect(hostID: UUID) async {
        guard let host = store?.host(id: hostID) else { return }
        if hostSSH[hostID] == nil {
            hostSSH[hostID] = SSHClient(profile: host)
        }
        _ = await recoverHost(hostID, userInitiated: true, forceProbe: true)
    }

    /// 探测这台主机的 ControlMaster。还通就原样返回，不碰 Agent 进程；不通才拆掉 master 并重连。
    /// 发送前传 `forceProbe`，不吃唤醒后那几秒的缓存。
    private func recoverHost(_ hostID: UUID, userInitiated: Bool, forceProbe: Bool = false) async -> Bool {
        if let existing = hostRecovery[hostID] {
            return await existing.value
        }
        let task = Task { @MainActor in
            await self.performRecoverHost(hostID, userInitiated: userInitiated, forceProbe: forceProbe)
        }
        hostRecovery[hostID] = task
        let ok = await task.value
        // 只有创建者会走到这里；后来的调用方在上面直接等同一个 task。
        hostRecovery[hostID] = nil
        return ok
    }

    private func performRecoverHost(_ hostID: UUID, userInitiated: Bool, forceProbe: Bool) async -> Bool {
        guard let client = hostSSH[hostID] else { return false }
        if !userInitiated, !forceProbe, await client.wasRecentlyAlive() {
            return true
        }
        let alive = await client.confirmAlive()
        guard hostSSH[hostID] != nil else { return false }
        if alive {
            if !connectedHostIDs.contains(hostID) || failedHostIDs.contains(hostID) {
                markHostConnected(hostID, client: client)
                restoreHostWorkspacesConnected(hostID)
            }
            return true
        }
        let reason = await client.disconnectReason ?? "连接已断开"
        connectedHostIDs = connectedHostIDs.subtracting([hostID])
        failedHostIDs = failedHostIDs.subtracting([hostID])
        connectingHostIDs.insert(hostID)
        hostFailure[hostID] = reason
        if selectedHostID == hostID {
            status = .connecting
        }
        touchHostLink()
        reconnectingHostIDs.insert(hostID)
        defer { reconnectingHostIDs.remove(hostID) }
        do {
            try await client.reestablish()
            guard hostSSH[hostID] != nil else {
                connectingHostIDs.remove(hostID)
                touchHostLink()
                return false
            }
            markHostConnected(hostID, client: client)
            if selectedHostID == hostID {
                ssh = client
            }
            restoreHostWorkspacesConnected(hostID)
            // 只有探测失败后才会走到这里。活着的会话在上面的 `alive` 分支已经返回了。
            await discardBridgesAfterReconnect(hostID)
            return true
        } catch {
            let message = error.localizedDescription
            markHostLinkFailed(hostID, reason: message)
            if selectedHostID == hostID, userInitiated {
                appendSystem("重新连接失败: \(message)", isError: true)
            }
            return false
        }
    }

    private func restoreHostWorkspacesConnected(_ hostID: UUID) {
        for (cid, var snap) in workspaces where snap.hostID == hostID {
            snap.status = .connected
            workspaces[cid] = snap
        }
        if selectedHostID == hostID {
            status = .connected
            saveWorkspaceIfNeeded()
        }
    }

    /// 旧 master 已经退出。把还挂在它上面的本地 ssh 清掉，忙着的那一轮收个尾，
    /// 否则界面会停在「运行中」，下一次发送又写进一条已经死掉的管道。
    private func discardBridgesAfterReconnect(_ hostID: UUID) async {
        if selectedHostID == hostID {
            await bridge?.resetAfterConnectionLoss()
            bridgeIsStarted = false
            if let id = activeConversationID {
                noteLinkDroppedDuringTurn(conversationID: id)
            }
        }
        let background = workspaces.compactMap { cid, snap -> UUID? in
            guard snap.hostID == hostID, cid != activeConversationID else { return nil }
            return cid
        }
        for cid in background {
            await workspaces[cid]?.bridge?.resetAfterConnectionLoss()
            if var snap = workspaces[cid] {
                snap.bridgeIsStarted = false
                workspaces[cid] = snap
            }
            noteLinkDroppedDuringTurn(conversationID: cid)
        }
    }

    private func noteLinkDroppedDuringTurn(conversationID: UUID) {
        let text = "SSH 连接已断开，这一轮已中断"
        if conversationID == activeConversationID {
            guard isAgentBusy || isAgentStopping else { return }
            isAgentStopping = false
            isAgentBusy = false
            pendingPrompts = []
            flushStreamBuffer()
            Self.finishTurn(messages: &chatMessages)
            turnStartedAt = nil
            appendSystem(text, isError: true)
            saveWorkspaceIfNeeded()
        } else if var snap = workspaces[conversationID], snap.isAgentBusy || snap.isAgentStopping {
            snap.isAgentStopping = false
            snap.isAgentBusy = false
            snap.pendingPrompts = []
            Self.publishStreamBuffer(streamBuffer: &snap.streamBuffer, messages: &snap.chatMessages)
            Self.finishTurn(messages: &snap.chatMessages)
            snap.turnStartedAt = nil
            snap.chatMessages.append(Self.makeSystemMessage(text, isError: true))
            workspaces[conversationID] = snap
            setBusy(false, conversationID: conversationID)
        }
    }

    private func touchHostLink() {
        hostLinkRevision += 1
    }

    /// `isAgentBusy` describes whichever conversation is active *now*, so every write to it is
    /// attributed to the active row. Background turns are cleared from the event handlers instead.
    private func mirrorBusyState() {
        guard let id = activeConversationID else { return }
        setBusy(isAgentBusy, conversationID: id)
    }

    private func setBusy(_ busy: Bool, conversationID: UUID) {
        if busy {
            busyConversationIDs.insert(conversationID)
        } else {
            busyConversationIDs.remove(conversationID)
        }
    }

    func selectConversation(id: UUID?, store: HostStore) {
        self.store = store
        if activeConversationID == id {
            return
        }
        // 这一段全在主线程同步跑完，下一帧之前就会落定，所以走开的那次 loading 不会闪。
        // 挑中一段新对话时由 beginPreparing() 重新点亮；选到无处可去（对话被删）时保持熄灭。
        finishPreparing(token: prepareToken)
        if let oldID = activeConversationID {
            // 内存里先换上离开前的记录，磁盘写入交给 HostStore 的队列，不挡住切对话。
            persistChatIfNeeded(conversationID: oldID, store: store, immediate: true)
            workspaces[oldID] = captureWorkspace()
            // 这次已经入队，丢掉还在等的流式刷盘，避免用更旧的快照再写一遍。
            cancelPendingPersist()
        }
        activeConversationID = id

        guard let id,
              let conv = store.conversation(id: id),
              let host = store.host(id: conv.hostID),
              let project = store.project(id: conv.projectID) else {
            selectedConversationID = id
            selectedHostID = nil
            selectedProjectID = nil
            applyWorkspace(nil)
            if let id { dropAttention(id) }
            return
        }

        selectedConversationID = id
        dropAttention(id)
        selectedHostID = host.id
        selectedProjectID = project.id
        agentKind = conv.agentKind

        if var snap = workspaces[id] {
            snap.agentKind = conv.agentKind
            if snap.remotePath.isEmpty || snap.remotePath == "~" {
                snap.remotePath = project.remotePath
            }
            applyWorkspace(snap)
            let token = beginPreparing()
            Task { await ensureConnected(host: host, conversationID: id, agentKind: conv.agentKind, projectPath: project.remotePath, store: store, prepareToken: token) }
            // 快照里的 git 状态是离开这段对话那一刻读的，期间远端可能已经被 Agent 或别的
            // 终端改过。`ensureConnected` 只在 `gitState == nil` 时补读，所以这里得自己刷。
            // 没有活连接时 `refreshGit` 的 guard 会挡下，不会白跑。
            Task { await refreshGitThrottled() }
            scheduleRecapIfStale(conversationID: id, store: store)
        } else {
            var fresh = ConversationWorkspace(hostID: host.id, projectID: project.id)
            fresh.agentKind = conv.agentKind
            fresh.remotePath = project.remotePath
            fresh.chatMessages = ChatMessage.closingInterruptedTurns(conv.messages.map { $0.asChatMessage() })
            fresh.subagents = (conv.subagents ?? []).map { $0.asSubagentRun() }
            // 摘要以消息形式和时间线一起读回来，落盘的 `ConversationItem.recap` 只作为
            // 老数据的兜底（摘要行的字段是后加的，早先的摘要不在消息里）。
            if let last = fresh.chatMessages.last(where: { $0.isRecap == true }) {
                fresh.recap = last.text
                fresh.recapUpdatedAt = last.recapUpdatedAt ?? last.createdAt
            } else {
                fresh.recap = conv.recap
                fresh.recapUpdatedAt = conv.recapUpdatedAt
            }
            fresh.liveThinking = Self.latestEpisodeThinking(buffer: nil, messages: fresh.chatMessages)
            applyWorkspace(fresh)
            let token = beginPreparing()
            Task { await ensureConnected(host: host, conversationID: id, agentKind: conv.agentKind, projectPath: project.remotePath, store: store, prepareToken: token) }
            scheduleRecapIfStale(conversationID: id, store: store)
        }
    }

    /// Agent selection in the new-conversation sheet; remembers the last choice.
    @Published var newConversationAgentKind: AgentKind = .claude

    func openNewConversationSheet(hostID: UUID?, projectID: UUID? = nil) {
        newConversationHostID = hostID ?? selectedHostID
        newConversationUseExistingProject = true
        if let projectID, let project = store?.project(id: projectID) {
            newConversationSelectedProjectID = project.id
            newConversationProjectName = project.name
            newConversationProjectPath = project.remotePath
            newConversationProjectFixed = true
        } else if let hostID, let first = store?.projects(hostID: hostID).first {
            newConversationSelectedProjectID = first.id
            newConversationProjectName = first.name
            newConversationProjectPath = first.remotePath
            newConversationProjectFixed = false
        } else {
            newConversationSelectedProjectID = nil
            newConversationProjectName = ""
            newConversationProjectPath = ""
            newConversationProjectFixed = false
        }
        showNewConversation = true
    }

    func createConversation(store: HostStore) {
        self.store = store
        guard let hostID = newConversationHostID,
              store.host(id: hostID) != nil else { return }

        let project: ProjectItem
        if newConversationUseExistingProject,
           let pid = newConversationSelectedProjectID,
           let existing = store.project(id: pid) {
            project = existing
        } else {
            let path = newConversationProjectPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { return }
            let name = newConversationProjectName.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackName = (path as NSString).lastPathComponent
            project = store.upsertProject(
                ProjectItem(
                    hostID: hostID,
                    name: name.isEmpty ? (fallbackName.isEmpty ? path : fallbackName) : name,
                    remotePath: path
                )
            )
        }

        let conv = store.createConversation(
            hostID: hostID,
            projectID: project.id,
            agentKind: newConversationAgentKind,
            title: "新对话"
        )
        showNewConversation = false
        selectConversation(id: conv.id, store: store)
    }

    /// Copy the transcript into a sibling conversation and remember how to fork the remote
    /// session. The CLI fork itself waits for the first send (a blank process started here
    /// would resume nothing and then ignore the fork). Refuses a busy conversation: the
    /// copied history would not match the remote turn still in flight.
    func forkConversation(id: UUID, through messageID: ChatMessage.ID? = nil, store: HostStore) {
        self.store = store
        guard !busyConversationIDs.contains(id) else {
            if selectedConversationID == id {
                appendSystem("对话正在进行，结束后才能分叉", isError: true)
            }
            return
        }
        guard let source = store.conversation(id: id) else { return }
        let messages: [ChatMessage]
        let runs: [SubagentRun]
        if id == activeConversationID {
            messages = chatMessages
            runs = subagents
        } else if let snap = workspaces[id] {
            messages = snap.chatMessages
            runs = snap.subagents
        } else {
            messages = source.messages.map { $0.asChatMessage() }
            runs = (source.subagents ?? []).map { $0.asSubagentRun() }
        }
        let child: ConversationItem
        do {
            child = try ConversationFork.make(
                source: source,
                messages: messages,
                subagents: runs,
                through: messageID,
                busy: false
            )
        } catch {
            if selectedConversationID == id {
                appendSystem("无法从这条消息分叉", isError: true)
            }
            return
        }
        store.addForkedConversation(child)
        selectConversation(id: child.id, store: store)
    }

    func renameActiveConversation(_ title: String, store: HostStore) {
        guard let id = selectedConversationID else { return }
        store.renameConversation(id: id, title: title)
    }

    func removeConversation(id: UUID, store: HostStore) {
        let snap = workspaces.removeValue(forKey: id)
        busyConversationIDs.remove(id)
        dropAttention(id)
        store.removeConversation(id: id)
        Task {
            await snap?.bridge?.stop()
            snap?.terminals.forEach { $0.stop() }
        }
        if activeConversationID == id {
            activeConversationID = nil
            selectedConversationID = nil
            applyWorkspace(nil)
        }
        syncAskBadge()
    }

    func removeProject(id: UUID, store: HostStore) {
        let convIDs = store.conversations(projectID: id).map(\.id)
        for cid in convIDs {
            let snap = workspaces.removeValue(forKey: cid)
            busyConversationIDs.remove(cid)
            dropAttention(cid)
            Task {
                await snap?.bridge?.stop()
                snap?.terminals.forEach { $0.stop() }
            }
            if activeConversationID == cid {
                activeConversationID = nil
                selectedConversationID = nil
                applyWorkspace(nil)
            }
        }
        store.removeProject(id: id)
        syncAskBadge()
    }

    func removeHost(id: UUID, store: HostStore) {
        let convIDs = store.conversations.filter { $0.hostID == id }.map(\.id)
        for cid in convIDs {
            let snap = workspaces.removeValue(forKey: cid)
            busyConversationIDs.remove(cid)
            dropAttention(cid)
            Task {
                await snap?.bridge?.stop()
                snap?.terminals.forEach { $0.stop() }
            }
        }
        Task {
            await hostSSH[id]?.disconnect()
            hostSSH[id] = nil
        }
        markHostNotConnected(id)
        store.removeHost(id: id)
        if selectedHostID == id {
            activeConversationID = nil
            selectedConversationID = nil
            selectedHostID = nil
            selectedProjectID = nil
            applyWorkspace(nil)
        }
        syncAskBadge()
    }

    // MARK: - Workspace snapshot

    /// 一段已有缓存、但缓存里缺东西的 workspace 需要在切回时补读什么。都齐了返回 nil，
    /// `ensureConnected` 便只把连接引用接回去。
    ///
    /// 缺件只可能来自更早的版本：那时这些字段还没进 workspace，或那时 `remotePath` 会重置成
    /// `~`。不能改成「每次都补读」——那正是切回时要等的那几次 SSH 往返。
    private func needsPrime(_ w: ConversationWorkspace) -> (files: Bool, git: Bool)? {
        var files = w.files.isEmpty
        if !files,
           let project = store?.project(id: w.projectID),
           !project.remotePath.isEmpty,
           w.remotePath.isEmpty || w.remotePath == "~" {
            // 文件列表还在，但目录没了（老缓存不存 remotePath）。拿项目目录当线索补读一次。
            files = true
        }
        // 非 git 项目本来就永远是 unavailable，反复去问一次仓库状态没有意义。
        let git = w.gitState == nil && w.projectID != UUID()
        guard files || git else { return nil }
        return (files, git)
    }

    private func captureWorkspace() -> ConversationWorkspace {
        ConversationWorkspace(
            hostID: selectedHostID ?? UUID(),
            projectID: selectedProjectID ?? UUID(),
            bridge: bridge,
            remoteFS: remoteFS,
            terminals: terminals,
            activeTerminalID: activeTerminalID,
            status: status,
            chatMessages: chatMessages,
            composerText: composerText,
            composerImages: composerImages,
            isAgentBusy: isAgentBusy,
            isAgentStopping: isAgentStopping,
            bridgeIsStarted: bridgeIsStarted,
            remoteSlashCommandNames: remoteSlashCommandNames,
            remotePath: remotePath,
            files: files,
            selectedFilePath: selectedFilePath,
            editorText: editorText,
            editorOriginal: editorOriginal,
            fileError: fileError,
            agentKind: agentKind,
            streamBuffer: streamBuffer,
            turnStartedAt: turnStartedAt,
            contextUsage: contextUsage,
            subagents: subagents,
            openSubagentID: openSubagentID,
            showSubagentPanel: showSubagentPanel,
            showFilesPanel: showFilesPanel,
            gitState: gitState,
            branches: branches,
            todos: todos,
            pendingPrompts: pendingPrompts,
            recap: recap,
            recapUpdatedAt: recapUpdatedAt,
            liveThinking: liveThinking,
            turnDismissed: turnDismissed
        )
    }

    private func applyWorkspace(_ snap: ConversationWorkspace?) {
        let s = snap ?? ConversationWorkspace(hostID: UUID(), projectID: UUID())
        // SSH is shared per host — only refresh reference, don't tear down.
        if let hid = selectedHostID {
            ssh = hostSSH[hid]
        } else {
            ssh = nil
        }
        bridge = s.bridge
        remoteFS = s.remoteFS
        terminals = s.terminals
        activeTerminalID = s.activeTerminalID ?? s.terminals.first?.id
        status = s.status
        // Keep green when SSH is still alive; only preserve an explicit failure from the snapshot.
        if let hid = selectedHostID,
           connectedHostIDs.contains(hid),
           connectingHostIDs.contains(hid) == false {
            switch status {
            case .idle, .connected, .connecting:
                status = .connected
            case .failed:
                break
            }
        }
        // 快照里可能还写着「已连接」——那是休眠前存下来的。主机已经失败时以主机状态为准，
        // 否则切回这段对话会把红灯盖回绿色。
        if let hid = selectedHostID,
           !connectedHostIDs.contains(hid),
           !connectingHostIDs.contains(hid),
           let reason = hostFailure[hid] {
            status = .failed(reason)
        }
        chatMessages = s.chatMessages
        composerText = s.composerText
        composerImages = s.composerImages
        isAgentBusy = s.isAgentBusy
        isAgentStopping = s.isAgentStopping
        bridgeIsStarted = s.bridgeIsStarted
        remotePath = s.remotePath
        // 缓存里还是占位的 `~` 时先用项目目录顶上：文件页立刻显示对的地方，而不是先闪一下
        // home 再跳过去。`~` 原样交给 `refreshFiles`，它自己会展开。
        if (remotePath.isEmpty || remotePath == "~"),
           let id = selectedProjectID,
           let project = store?.project(id: id),
           !project.remotePath.isEmpty {
            remotePath = project.remotePath
        }
        files = s.files
        selectedFilePath = s.selectedFilePath
        editorText = s.editorText
        editorOriginal = s.editorOriginal
        fileError = s.fileError
        agentKind = s.agentKind
        streamBuffer = s.streamBuffer
        turnStartedAt = s.turnStartedAt
        contextUsage = s.contextUsage
        subagents = s.subagents
        // A panel left pointing at a subagent this conversation does not have would open empty.
        openSubagentID = s.openSubagentID.flatMap { id in
            s.subagents.contains { $0.id == id } ? id : nil
        }
        showSubagentPanel = s.showSubagentPanel && openSubagentID != nil
        showFilesPanel = s.showFilesPanel && !showSubagentPanel
        gitState = s.gitState
        branches = s.branches
        branchError = nil
        todos = s.todos
        pendingPrompts = s.pendingPrompts
        recap = s.recap
        recapUpdatedAt = s.recapUpdatedAt
        // 切走再切回时上一次请求的结果已经丢了，新对话从头开始等。
        recapIsPending = false
        // 连同作废上一次的超时任务：它守在别处，到点会把这个新对话的等待状态清掉。
        recapRequestGeneration += 1
        liveThinking = s.liveThinking
        turnDismissed = s.turnDismissed
        remoteSlashCommandNames = s.remoteSlashCommandNames
    }

    private func saveWorkspaceIfNeeded() {
        guard let id = activeConversationID else { return }
        workspaces[id] = captureWorkspace()
    }

    private func persistChatIfNeeded(conversationID: UUID, store: HostStore, immediate: Bool = false) {
        let messages: [ChatMessage]
        if conversationID == activeConversationID {
            messages = chatMessages
        } else {
            messages = workspaces[conversationID]?.chatMessages ?? []
        }
        guard var conv = store.conversation(id: conversationID) else { return }
        // Only store non-empty user/assistant/system/tool content. A subagent row has no
        // text of its own — its card is the whole payload. 摘要行同样带正文，不需要特例。
        conv.messages = messages
            .filter {
                !$0.text.isEmpty || !$0.thinking.isEmpty || !$0.toolCalls.isEmpty
                    || !$0.images.isEmpty || $0.subagent != nil
                    // 空回合头只带计时起点，丢掉它重启后「已处理」会失去起点。
                    || $0.turnStartedAt != nil
            }
            .map { StoredChatMessage(from: $0) }
        let runs = conversationID == activeConversationID
            ? subagents
            : (workspaces[conversationID]?.subagents ?? [])
        conv.subagents = runs.map { StoredSubagentRun(from: $0) }
        // 摘要的最新快照也单存一份（消息里已有一条），老版本写下的 tree.json 只靠它。
        if conversationID == activeConversationID {
            conv.recap = recap
            conv.recapUpdatedAt = recapUpdatedAt
        } else if let snap = workspaces[conversationID] {
            conv.recap = snap.recap
            conv.recapUpdatedAt = snap.recapUpdatedAt
        }
        if let firstUser = messages.first(where: { $0.role == .user && !$0.text.isEmpty }) {
            let title = String(firstUser.text.prefix(24))
            if conv.title == "新对话" || conv.title.isEmpty {
                conv.title = title
            }
        }
        store.updateConversation(conv, immediate: immediate)
    }

    // MARK: - Connect (shared SSH per host)

    /// Sidebar/host indicator: real per-host SSH state, not just the active workspace.
    /// A failure is remembered on the host, so a row that is not selected still turns red.
    func connectionStatus(hostID: UUID) -> ConnectionStatus {
        _ = hostLinkRevision
        let failure = failedHostIDs.contains(hostID) ? (hostFailure[hostID] ?? "连接已断开") : nil
        let phase = HostLinkStatus.resolve(
            isSelected: hostID == selectedHostID,
            isConnected: connectedHostIDs.contains(hostID),
            isConnecting: connectingHostIDs.contains(hostID),
            failure: failure,
            selected: hostLinkPhase(status)
        )
        return connectionStatus(phase)
    }

    private func hostLinkPhase(_ status: ConnectionStatus) -> HostLinkPhase {
        switch status {
        case .idle: return .idle
        case .connecting: return .connecting
        case .connected: return .connected
        case .failed(let message): return .failed(message)
        }
    }

    private func connectionStatus(_ phase: HostLinkPhase) -> ConnectionStatus {
        switch phase {
        case .idle: return .idle
        case .connecting: return .connecting
        case .connected: return .connected
        case .failed(let message): return .failed(message)
        }
    }

    private func markHostConnected(_ hostID: UUID, client: SSHClient) {
        hostSSH[hostID] = client
        connectingHostIDs.remove(hostID)
        hostFailure.removeValue(forKey: hostID)
        failedHostIDs = failedHostIDs.subtracting([hostID])
        connectedHostIDs = connectedHostIDs.union([hostID])
        touchHostLink()
    }

    private func markHostNotConnected(_ hostID: UUID) {
        connectingHostIDs.remove(hostID)
        connectedHostIDs = connectedHostIDs.subtracting([hostID])
        touchHostLink()
    }

    private func markHostLinkFailed(_ hostID: UUID, reason: String) {
        let brief = SSHTransportFailure.summary(reason)
        hostFailure[hostID] = brief
        failedHostIDs = failedHostIDs.union([hostID])
        connectingHostIDs.remove(hostID)
        connectedHostIDs = connectedHostIDs.subtracting([hostID])
        for (cid, var snap) in workspaces where snap.hostID == hostID {
            snap.status = .failed(brief)
            workspaces[cid] = snap
        }
        if selectedHostID == hostID {
            status = .failed(brief)
            saveWorkspaceIfNeeded()
        }
        touchHostLink()
    }

    /// Cache the probed platform on the host so the sidebar can label it while offline.
    private func recordHostOS(hostID: UUID, client: SSHClient) async {
        guard let os = await client.osKind,
              let host = store?.host(id: hostID),
              host.remoteOS != os else { return }
        var updated = host
        updated.remoteOS = os
        store?.upsert(updated)
    }

    /// 让一段对话可以开始聊天：连主机、拉起 bridge、读取远端文件和 Git 状态。
    ///
    /// 只要还有一个 async 点没回来，界面就一直盖着 loading（`isPreparingConversation`）——
    /// 这中间的输入框是能打字但发不出去的，不给提示就会被当成「点了没反应」。票走
    /// `prepareToken`，切走再切回时旧任务不能替新一轮收尾。
    private func ensureConnected(host: HostProfile, conversationID: UUID, agentKind: AgentKind, projectPath: String, store: HostStore, prepareToken token: Int) async {
        defer { finishPreparing(token: token) }
        if hostSSH[host.id] != nil {
            // 缓存的客户端在睡眠之后仍报已连接。先探测；还通就走下面的快路径，不重读文件。
            let recent: Bool
            if let cached = hostSSH[host.id] {
                recent = await cached.wasRecentlyAlive()
            } else {
                recent = false
            }
            if !recent {
                let ok = await recoverHost(host.id, userInitiated: false)
                guard ok, hostSSH[host.id] != nil else {
                    guard activeConversationID == conversationID else { return }
                    return
                }
            }
            guard let client = hostSSH[host.id] else { return }
            // 已经有缓存的对话只需把引用接回来：文件列表、Git 状态和持久会话
            // 都在切走时随 workspace 保存了，重读一遍不会带来新信息，只是让切回时又等一遍
            // SSH 往返、界面再盖一次「正在准备会话」。只有真正缺东西时才去读（见 needsPrime）。
            let resuming = workspaces[conversationID].flatMap { needsPrime($0) }
            ssh = client
            if remoteFS == nil {
                remoteFS = RemoteFS(ssh: client, profile: host)
            }
            if terminals.isEmpty {
                let term = TerminalSession(profile: host, controlPath: client.controlPath)
                terminals = [term]
                activeTerminalID = term.id
            }
            if status != .connected {
                status = .connected
            }
            if bridge == nil {
                bridge = AgentBridge(ssh: client, profile: host, agentKind: agentKind)
            }
            if let prime = resuming {
                if prime.files {
                    if let fs = remoteFS, let expanded = try? await fs.expandPath(projectPath) {
                        remotePath = expanded
                    }
                    await refreshFiles()
                }
                if prime.git { await refreshGit() }
            } else if workspaces[conversationID] == nil {
                if let fs = remoteFS, let expanded = try? await fs.expandPath(projectPath) {
                    remotePath = expanded
                }
                await refreshFiles()
                await refreshGit()
            }
            // 已有连接时也要先看运行目录：这条连接可能是切走对话时建的，当时还没恢复会话。
            await reapStaleRemoteRuns(client: client, conversationID: conversationID)
            if agentKind == .claude, !bridgeIsStarted {
                await startPersistentClaude()
            }
            saveWorkspaceIfNeeded()
            if conversationID == activeConversationID {
                persistChatIfNeeded(conversationID: conversationID, store: store)
            }
            return
        }

        // 这台主机正在别处连接中：界面继续等那一次的结果，这里不另开一条。
        if connectingHostIDs.contains(host.id) { return }
        connectingHostIDs.insert(host.id)
        status = .connecting
        let client = SSHClient(profile: host)
        do {
            try await client.connect()
            markHostConnected(host.id, client: client)
            await recordHostOS(hostID: host.id, client: client)
            // 恢复 claudeSessionID / grokSessionID 之前先停掉上次退出留下的远端 CLI。
            await reapStaleRemoteRuns(client: client, conversationID: conversationID)
            guard activeConversationID == conversationID else {
                // still cache SSH for later
                return
            }
            ssh = client
            bridge = AgentBridge(ssh: client, profile: host, agentKind: agentKind)
            remoteFS = RemoteFS(ssh: client, profile: host)
            let term = TerminalSession(profile: host, controlPath: client.controlPath)
            terminals = [term]
            activeTerminalID = term.id
            status = .connected
            if let fs = remoteFS, let expanded = try? await fs.expandPath(projectPath) {
                remotePath = expanded
            }
            await refreshFiles()
            await refreshGit()
            if agentKind == .claude {
                await startPersistentClaude()
            } else if agentKind == .grok {
                // A cold connect means any grok ACP session this conversation had is gone —
                // the process died with the old connection. The first send relaunches it and
                // `session/resume` reattaches the stored session, so start unstarted and let
                // the send path drive the handshake rather than holding a stale `bridgeIsStarted`.
                bridgeIsStarted = false
            }
        } catch {
            // 用户可能已经切到别的对话。失败记在主机上，侧边栏未选中的那一行也要变红。
            markHostLinkFailed(host.id, reason: error.localizedDescription)
            guard activeConversationID == conversationID else { return }
            appendSystem("连接失败: \(error.localizedDescription)", isError: true)
        }
        saveWorkspaceIfNeeded()
    }

    func disconnectCurrentHost() async {
        guard let hid = selectedHostID else { return }
        // 断开就是明确放弃这一轮准备，loading 必须跟着收，否则会一直盖着不放。
        finishPreparing(token: prepareToken)
        // Stop agent bridges on this host's workspaces
        for (cid, var snap) in workspaces where snap.hostID == hid {
            await snap.bridge?.stop()
            snap.terminals.forEach { $0.stop() }
            snap.bridge = nil
            snap.bridgeIsStarted = false
            snap.terminals = []
            snap.activeTerminalID = nil
            snap.status = .idle
            // 远端状态是连着主机读到的，连接没了它就不再成立。
            snap.gitState = nil
            snap.branches = []
            workspaces[cid] = snap
        }
        await hostSSH[hid]?.disconnect()
        hostSSH[hid] = nil
        hostFailure.removeValue(forKey: hid)
        failedHostIDs = failedHostIDs.subtracting([hid])
        markHostNotConnected(hid)
        if selectedHostID == hid {
            bridge = nil
            remoteFS = nil
            terminals.forEach { $0.stop() }
            terminals = []
            activeTerminalID = nil
            bridgeIsStarted = false
            status = .idle
            gitState = nil
            branches = []
            saveWorkspaceIfNeeded()
        }
    }

    // MARK: - Terminals

    /// 终端属于当前项目。远端 shell 一开始就在项目目录里，不把 `cd` 打进 PTY：
    /// 打进去会被回显，用户会看见先停在 `~` 再跳目录。
    func startTerminal(_ term: TerminalSession) {
        guard !term.isRunning, !term.hasOutput, !term.isLaunching else { return }
        guard let ssh, let project = projectDirectory() else {
            term.start()
            return
        }
        term.beginLaunch()
        Task { [weak term] in
            let kind = await ssh.shellKind
            guard let term, term.isLaunching else { return }
            term.start(initialCommand: ShellQuoting.interactiveShellCommand(in: project, kind: kind))
        }
    }

    private func projectDirectory() -> String? {
        guard let id = selectedProjectID,
              let project = store?.project(id: id) else { return nil }
        let path = project.remotePath.trimmingCharacters(in: .whitespaces)
        return path.isEmpty ? nil : path
    }

    func addTerminal() {
        guard let hid = selectedHostID, let host = store?.host(id: hid), let ssh else { return }
        let term = TerminalSession(profile: host, controlPath: ssh.controlPath)
        terminals.append(term)
        activeTerminalID = term.id
        if status == .connected {
            startTerminal(term)
        }
        saveWorkspaceIfNeeded()
    }

    func closeTerminal(id: UUID) {
        guard let idx = terminals.firstIndex(where: { $0.id == id }) else { return }
        terminals.remove(at: idx).stop()
        if activeTerminalID == id {
            let next = min(idx, terminals.count - 1)
            activeTerminalID = terminals.indices.contains(next) ? terminals[next].id : nil
        }
        saveWorkspaceIfNeeded()
    }

    func selectTerminal(id: UUID) {
        guard terminals.contains(where: { $0.id == id }) else { return }
        activeTerminalID = id
        saveWorkspaceIfNeeded()
    }

    // MARK: - Chat

    private func appendSystem(_ text: String, isError: Bool = false) {
        chatMessages.append(Self.makeSystemMessage(text, isError: isError))
    }

    /// Bind the CLI-side uuid to the user message just appended. Only claude mints one, and
    /// only this app's outbound messages carry it — the id is what `--rewind-files` keys on.
    ///
    /// 同一处顺手记下对话回退锚点：此刻的 `lastClaudeEntryUUID` 正是「这条消息之前最后一条
    /// entry」。它必须在这一刻快照，之后被后续轮次覆盖就再也还原不出这条消息的边界了。
    private func attachClaudeUserMessageID(_ userMessageID: String?) {
        guard let userMessageID, !userMessageID.isEmpty else { return }
        guard let index = chatMessages.lastIndex(where: { $0.role == .user }) else { return }
        chatMessages[index].claudeUserMessageID = userMessageID
        chatMessages[index].claudeRewindAnchor = lastClaudeEntryUUID
        saveWorkspaceIfNeeded()
    }

    /// 把远端文件回退到这条用户消息之前的状态。
    ///
    /// `--rewind-files` 会自己 `--resume` 同一个 session，和常驻进程抢同一份会话，所以先停、
    /// 跑完再拉回来。界面历史不动：远端 session 内部并不会因为回退文件而丢掉后面几轮，
    /// 截断本地记录只会造出一个两边都对不上的状态。
    func rewindFiles(to messageID: ChatMessage.ID) async {
        guard agentKind == .claude, let bridge else {
            appendSystem("只有 Claude 支持文件回退", isError: true)
            return
        }
        guard !isAgentBusy else {
            appendSystem("当前正在处理，结束后再试", isError: true)
            return
        }
        guard let message = chatMessages.first(where: { $0.id == messageID }),
              let userMessageID = message.claudeUserMessageID, !userMessageID.isEmpty else {
            appendSystem("这条消息没有可回退的文件快照（可能是旧记录或非本应用发出）", isError: true)
            return
        }
        guard let convID = selectedConversationID,
              let sessionID = store?.conversation(id: convID)?.claudeSessionID,
              !sessionID.isEmpty else {
            appendSystem("会话尚未建立，无法回退", isError: true)
            return
        }

        isAgentBusy = true
        await bridge.stop()
        bridgeIsStarted = false
        do {
            let output = try await bridge.rewindFiles(userMessageID: userMessageID, workdir: remotePath)
            let detail = Self.compactError(output)
            // CLI 报成功但把文件列为 skipped 时，文件其实没被还原。这时不能顺着它说「已回退」，
            // 否则用户以为好了、实际没变——照实说明并保留它给的原因。
            if detail.contains("skipped") {
                appendSystem("回退未完全生效，部分文件被跳过：\(detail)", isError: true)
            } else {
                appendSystem(detail.isEmpty ? "已回退到这条消息之前的文件状态"
                                            : "已回退到这条消息之前的文件状态：\(detail)")
            }
        } catch {
            appendSystem("文件回退失败：\(Self.compactError(error.localizedDescription))", isError: true)
        }
        // 无论成败都拉回来：失败也必须有会话可用，否则用户就卡在「已停止」上。
        guard convID == selectedConversationID else { return }
        await startPersistentClaude()
        isAgentBusy = false
    }

    /// 回到这条用户消息之前，**连带对话一起**。
    ///
    /// 与 `rewindFiles(to:)` 分开，是因为这一步**不可逆**：`--resume-session-at` 一提交，
    /// 之后的轮次在模型上下文里就永久消失了（实测普通 `--resume` 也回不来）。文件回退可以
    /// 重来，对话回退不行，所以界面上是两个动作、两段文案。
    ///
    /// 做法：本地记录截到这条消息之前 + 下一次拉起进程时带截断锚点。锚点是这条消息之前
    /// 最后一条 entry，所以那一轮的助手回复也会一起丢掉——与「回到我提问之前」的直觉一致。
    func rewindConversation(to messageID: ChatMessage.ID) async {
        guard agentKind == .claude, let bridge else {
            appendSystem("只有 Claude 支持对话回退", isError: true)
            return
        }
        guard !isAgentBusy else {
            appendSystem("当前正在处理，结束后再试", isError: true)
            return
        }
        guard let index = chatMessages.firstIndex(where: { $0.id == messageID }) else { return }
        guard let anchor = chatMessages[index].claudeRewindAnchor, !anchor.isEmpty else {
            appendSystem("这条消息是最早的一轮，没有更早的对话可以回到", isError: true)
            return
        }
        guard let convID = selectedConversationID,
              let sessionID = store?.conversation(id: convID)?.claudeSessionID,
              !sessionID.isEmpty else {
            appendSystem("会话尚未建立，无法回退", isError: true)
            return
        }

        isAgentBusy = true
        // 先落盘再截断：截的是内存里的数组，库里的记录同步写成同一个结果，否则切走再切回
        // 会把被丢掉的那几轮又读回来。
        chatMessages.removeSubrange(index...)
        lastClaudeEntryUUID = anchor
        saveWorkspaceIfNeeded()
        if let store {
            // 截断必须马上入队，否则进程在防抖窗口里退出会把删掉的几轮又读回来。
            persistChatIfNeeded(conversationID: convID, store: store, immediate: true)
        }

        await bridge.stop()
        bridgeIsStarted = false
        pendingResumeAnchor = anchor
        guard convID == selectedConversationID else {
            pendingResumeAnchor = nil
            isAgentBusy = false
            return
        }
        await startPersistentClaude()
        // 截断锚点只有活着到达 CLI 才算数。拉起失败时 `startPersistentClaude` 会退回一个全新
        // 会话——那时模型同样不记得之后的事，但走的是另一条路，不能报成「已按锚点截断」。
        if bridgeIsStarted {
            appendSystem("已回到这条消息之前：聊天记录与模型上下文都已截断，之后的轮次不再参与推理")
        } else {
            appendSystem("聊天记录已回到这条消息之前，但会话重连失败，请检查连接后重试", isError: true)
        }
        isAgentBusy = false
    }

    private static func makeSystemMessage(_ text: String, isError: Bool) -> ChatMessage {
        var msg = ChatMessage(role: .system, text: text, isError: isError)
        msg.isTip = text.contains("压缩")
        if AgentNotice.looksLikeNotice(text) {
            msg.isError = false
            msg.isNotice = true
        }
        return msg
    }

    /// `/compact` emits several events per turn (compacting → success boundary); keep one pill
    /// that updates in place instead of stacking a new row for each event.
    private func showCompactTip(_ text: String, isError: Bool) {
        var msg = Self.makeSystemMessage(text, isError: isError)
        if let id = compactTipID,
           let index = chatMessages.firstIndex(where: { $0.id == id }) {
            let existing = chatMessages[index].text
            // Don't downgrade a token-bearing result to the plain one that follows it.
            if existing.contains("tokens"), !text.contains("tokens") { return }
            msg.id = id
            chatMessages[index] = msg
        } else {
            compactTipID = msg.id
            chatMessages.append(msg)
        }
    }

    func addComposerImages(_ images: [AttachedImage]) {
        guard !images.isEmpty else { return }
        composerImages.append(contentsOf: images)
        saveWorkspaceIfNeeded()
    }

    func removeComposerImage(id: UUID) {
        composerImages.removeAll { $0.id == id }
        saveWorkspaceIfNeeded()
    }

    /// Persist pasted images under a temp dir and return remote absolute paths.
    private func uploadImages(_ images: [AttachedImage]) async throws -> [String] {
        guard let ssh else {
            throw SSHError.notConnected("SSH")
        }
        guard !images.isEmpty else { return [] }

        let kind = await ssh.shellKind
        let dirCmd = kind == .powershell
            ? "Write-Output $env:TEMP"
            : "printf '%s' \"${TMPDIR:-/tmp}\""
        let tmpOut = try await ssh.run(dirCmd)
        let tmpDir = tmpOut.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines).first ?? "/tmp"

        var remotePaths: [String] = []
        let fm = FileManager.default
        let localDir = fm.temporaryDirectory.appendingPathComponent("kingagent-paste-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: localDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: localDir) }

        for img in images {
            try Task.checkCancellation()
            let name = "paste-\(img.id.uuidString.prefix(8)).\(img.fileExtension)"
            let localURL = localDir.appendingPathComponent(name)
            try img.data.write(to: localURL)
            let remote: String
            if tmpDir.contains("\\") || tmpDir.contains(":") {
                remote = tmpDir + "\\" + name
            } else {
                remote = tmpDir.hasSuffix("/") ? tmpDir + name : tmpDir + "/" + name
            }
            try await ssh.uploadFile(localPath: localURL.path, remotePath: remote)
            remotePaths.append(remote)
        }
        return remotePaths
    }

    func sendPrompt(_ text: String) async {
        guard let conversationID = selectedConversationID,
              sendTasks[conversationID] == nil, !isAgentBusy, !isAgentStopping else { return }
        let id = UUID()
        let task = Task { await self.performSendPrompt(text, conversationID: conversationID) }
        sendTasks[conversationID] = (id, task)
        await task.value
        if sendTasks[conversationID]?.id == id { sendTasks[conversationID] = nil }
    }

    private func performSendPrompt(_ text: String, conversationID: UUID) async {
        guard !Task.isCancelled, selectedConversationID == conversationID else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let images = composerImages
        guard !trimmed.isEmpty || !images.isEmpty else { return }
        if let command = trimmed.split(whereSeparator: \.isWhitespace).first,
           command.hasPrefix("/"), SlashCommands.isModelControl(String(command.dropFirst())) {
            composerText = ""
            switch command.lowercased() {
            case "/model": appendSystem("请从输入框旁选择模型")
            case "/effort": appendSystem("请从输入框旁选择思考强度")
            default: appendSystem("请在 Agent CLI 中调整此设置")
            }
            return
        }
        guard !chatModelNeedsSelection else {
            appendSystem("旧模型 ID 无法自动迁移，请重新选择模型", isError: true)
            return
        }
        guard let bridge, let ssh else {
            appendSystem("尚未连接 Agent，请先连接主机", isError: true)
            return
        }
        // 发送前再探一次。链路还在时 `recoverHost` 直接返回，不停止正在用的 Agent 进程。
        if let hostID = store?.conversation(id: conversationID)?.hostID, hostSSH[hostID] != nil {
            let ok = await recoverHost(hostID, userInitiated: false, forceProbe: true)
            guard !Task.isCancelled, selectedConversationID == conversationID else { return }
            if !ok {
                appendSystem("连接已断开，自动重连失败。请点「重新连接」后再试", isError: true)
                return
            }
        }
        isAgentBusy = true
        var turnStarted = false
        defer {
            if !turnStarted, !Task.isCancelled {
                if selectedConversationID == conversationID {
                    isAgentBusy = false
                    saveWorkspaceIfNeeded()
                } else if var workspace = workspaces[conversationID] {
                    workspace.isAgentBusy = false
                    workspaces[conversationID] = workspace
                    setBusy(false, conversationID: conversationID)
                }
            }
        }
        // 切回对话时补读的目录还可能在路上，此时 remotePath 仍是保留的占位 `~`：照它拉起
        // 的会话会落在 home 而不是项目里。发送前现查一次。
        if remotePath.trimmingCharacters(in: .whitespaces) == "~",
           let project = projectDirectory(),
           let cmd = ShellQuoting.cdPwdCommand(for: project, kind: await ssh.shellKind) {
            let expanded = (try? await ssh.run(cmd))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !Task.isCancelled, selectedConversationID == conversationID else { return }
            remotePath = expanded.isEmpty ? project : expanded
        }
        guard !Task.isCancelled, selectedConversationID == conversationID else { return }
        composerText = ""
        composerImages = []
        // 输入框刚清空时就把这行顶上去。等流式落盘再改 updatedAt 的话，用户往往已经开始
        // 打下一句，侧边栏一重排就会冲掉焦点和光标。
        store?.bringConversationToFront(id: conversationID)

        // Always scp first so remote agents can Read the files by path.
        var remotePaths: [String] = []
        if !images.isEmpty {
            do {
                remotePaths = try await uploadImages(images)
            } catch {
                guard !Task.isCancelled, selectedConversationID == conversationID else { return }
                chatMessages.append(ChatMessage(role: .user, text: trimmed, images: images))
                appendSystem("图片上传失败: \(error.localizedDescription)", isError: true)
                isAgentBusy = false
                saveWorkspaceIfNeeded()
                return
            }
        }
        guard !Task.isCancelled, selectedConversationID == conversationID else { return }

        let pathNote = remotePaths
            .map { "图片文件（请直接读取/查看内容，不要只当作文件名）: \($0)" }
            .joined(separator: "\n")
        var outboundText = trimmed
        if !pathNote.isEmpty {
            outboundText = outboundText.isEmpty ? pathNote : outboundText + "\n\n" + pathNote
        }

        let displayText = trimmed.isEmpty ? "（\(images.count) 张图片）" : trimmed
        chatMessages.append(ChatMessage(role: .user, text: displayText, images: images))

        // auto title
        let titleSource = trimmed.isEmpty ? "图片消息" : trimmed
        if let cid = selectedConversationID, let store,
           let conv = store.conversation(id: cid), conv.title == "新对话" {
            store.renameConversation(id: cid, title: String(titleSource.prefix(24)))
        }
        turnStarted = true
        turnDismissed = false
        liveThinking = ""
        let turnStart = Date()
        turnStartedAt = turnStart
        // 处理状态一打开就挂上带起点的空回合：「已处理 Ns」从发送起跳，不等首条输出才进列表。
        let buf = ChatMessage(role: .assistant, text: "", turnStartedAt: turnStart)
        streamBuffer = buf
        chatMessages.append(buf)

        let convID = selectedConversationID
        // Apply on the main actor before returning: assistant text is appended in arrival
        // order, so the bridge must not hand over the next event until this one has landed.
        let onEvent: @Sendable (RemoteAgentEvent) async -> Void = { [weak self] event in
            await MainActor.run {
                self?.handle(event, conversationID: convID)
            }
        }

        // 后面的每个 await 都可能切换对话，运行参数必须属于发起发送的那一份工作区。
        let kind = agentKind
        let workdir = remotePath
        let conversation = store?.conversation(id: conversationID)
        let modelID = conversation?.modelID
        let effort = conversation?.thinkingEffort
        let permissionMode = conversation?.effectivePermissionMode ?? .fullAccess
        let resumeID = kind == .grok ? conversation?.grokSessionID : conversation?.claudeSessionID
        let nativeFork = conversation.flatMap { ConversationFork.nativeRequest(for: $0) }
        let forkWasPending = conversation?.forkPending == true
        // Captured before the first await. The user row and the empty turn buffer are already
        // on screen; the replay text is everything before them.
        let replayHistory = forkReplayHistory()
        var agentPrompt = outboundText
        if forkWasPending, nativeFork == nil {
            agentPrompt = ConversationFork.replayPrompt(history: replayHistory, prompt: outboundText)
        }
        do {
            if kind == .codex {
                try await bridge.runOnce(
                    prompt: agentPrompt, workdir: workdir, modelID: modelID, effort: effort,
                    permissionMode: permissionMode, onEvent: onEvent
                )
                if forkWasPending { completeFork(conversationID: conversationID, sessionID: nil) }
            } else {
                try Task.checkCancellation()
                let fork = nativeFork
                do {
                    try await bridge.start(
                        workdir: workdir,
                        resumeSessionID: fork == nil ? resumeID : nil,
                        modelID: modelID, effort: effort, permissionMode: permissionMode, fork: fork, onEvent: onEvent
                    )
                } catch AgentBridge.StartError.missingSession where fork == nil {
                    try Task.checkCancellation()
                    guard await bridge.stop() else {
                        throw SSHError.processFailed("停止旧 Agent 失败，请重试停止")
                    }
                    try Task.checkCancellation()
                    if var original = store?.conversation(id: conversationID), original.claudeSessionID == resumeID {
                        original.claudeSessionID = nil
                        store?.updateConversation(original)
                    }
                    try await bridge.start(workdir: workdir, modelID: modelID, effort: effort, permissionMode: permissionMode, onEvent: onEvent)
                    handle(.system("原 Claude 会话无法恢复，已开启新会话并重试"), conversationID: conversationID)
                } catch {
                    // A failed fork must not fall through to a blank session: the local
                    // transcript would then be the only copy of the context.
                    guard fork != nil, !Task.isCancelled, !(error is CancellationError) else { throw error }
                    guard await bridge.stop() else { throw error }
                    try Task.checkCancellation()
                    let note = ConversationFork.failoverNote(kind: kind, detail: error.localizedDescription)
                    markForkReplayed(conversationID: conversationID, note: note)
                    noteFork(note, conversationID: conversationID, isError: true)
                    agentPrompt = ConversationFork.replayPrompt(history: replayHistory, prompt: outboundText)
                    try await bridge.start(workdir: workdir, modelID: modelID, effort: effort, permissionMode: permissionMode, onEvent: onEvent)
                }
                try Task.checkCancellation()
                setBridgeStarted(true, conversationID: conversationID)
                do {
                    let userMessageID = try await bridge.send(agentPrompt, images: images)
                    if forkWasPending {
                        completeFork(conversationID: conversationID, sessionID: await bridge.activeSessionId)
                    }
                    if selectedConversationID == conversationID {
                        attachClaudeUserMessageID(userMessageID)
                    } else if let userMessageID, var workspace = workspaces[conversationID],
                              let index = workspace.chatMessages.lastIndex(where: { $0.role == .user }) {
                        workspace.chatMessages[index].claudeUserMessageID = userMessageID
                        workspaces[conversationID] = workspace
                    }
                } catch {
                    try Task.checkCancellation()
                    if error is CancellationError { throw error }
                    // 单次调用前也必须确认旧进程已退出，不能与旧任务并行执行。
                    guard await bridge.stop() else { throw error }
                    try Task.checkCancellation()
                    setBridgeStarted(false, conversationID: conversationID)
                    // 较紧的档位需要双向审批，单次调用无法提供。
                    guard permissionMode == .fullAccess else { throw error }
                    handle(.system("流式发送失败，改用单次调用：\(error.localizedDescription)"), conversationID: conversationID)
                    try await bridge.runOnce(
                        prompt: agentPrompt, workdir: workdir, modelID: modelID, effort: effort, onEvent: onEvent
                    )
                }
            }
        } catch {
            let requiresStop = await bridge.stopError != nil
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            handle(.error("发送失败: \(error.localizedDescription)"), conversationID: conversationID)
            setBridgeStarted(false, conversationID: conversationID)
            if requiresStop {
                if selectedConversationID == conversationID {
                    isAgentBusy = true
                } else if var workspace = workspaces[conversationID] {
                    workspace.isAgentBusy = true
                    workspaces[conversationID] = workspace
                    setBusy(true, conversationID: conversationID)
                }
            }
        }
        guard !Task.isCancelled else { return }
        if selectedConversationID == conversationID { saveWorkspaceIfNeeded() }
        if let store { persistChatIfNeeded(conversationID: conversationID, store: store) }
    }

    private func setBridgeStarted(_ started: Bool, conversationID: UUID) {
        if selectedConversationID == conversationID {
            bridgeIsStarted = started
        } else if var workspace = workspaces[conversationID] {
            workspace.bridgeIsStarted = started
            workspaces[conversationID] = workspace
        }
    }

    func stopAgent() async {
        guard let conversationID = selectedConversationID, !isAgentStopping else { return }
        let targetBridge = bridge
        turnDismissed = true
        isAgentStopping = true
        bridgeIsStarted = false
        pendingPrompts = []
        let sendTask = sendTasks.removeValue(forKey: conversationID)?.task
        sendTask?.cancel()
        saveWorkspaceIfNeeded()

        let stopped = await targetBridge?.stop() ?? true
        let stopError = stopped ? nil : await targetBridge?.stopError
        // 等待 SSH 期间可能切走对话，只结束原对话，不能清掉新对话的 busy / 计时。
        if selectedConversationID == conversationID {
            isAgentStopping = false
            if stopped {
                isAgentBusy = false
                recapIsPending = false
                flushStreamBuffer()
                Self.finishRunningSubagents(runs: &subagents, messages: &chatMessages, status: .failed)
                Self.finishInterruptedTools(messages: &chatMessages)
                Self.finishTurn(messages: &chatMessages)
                turnStartedAt = nil
                liveThinking = ""
            } else {
                turnDismissed = false
                isAgentBusy = true
                appendSystem("停止失败，请重试：\(stopError ?? "无法确认远端 Agent 已退出")", isError: true)
            }
            saveWorkspaceIfNeeded()
        } else if var workspace = workspaces[conversationID] {
            workspace.isAgentStopping = false
            workspace.turnDismissed = stopped
            workspace.bridgeIsStarted = false
            workspace.pendingPrompts = []
            workspace.isAgentBusy = !stopped
            if stopped {
                Self.publishStreamBuffer(streamBuffer: &workspace.streamBuffer, messages: &workspace.chatMessages)
                Self.finishRunningSubagents(runs: &workspace.subagents, messages: &workspace.chatMessages, status: .failed)
                Self.finishInterruptedTools(messages: &workspace.chatMessages)
                Self.finishTurn(messages: &workspace.chatMessages)
                workspace.turnStartedAt = nil
                workspace.liveThinking = ""
            } else {
                workspace.chatMessages.append(ChatMessage(role: .system,
                    text: "停止失败，请重试：\(stopError ?? "无法确认远端 Agent 已退出")", isError: true))
            }
            workspaces[conversationID] = workspace
            setBusy(!stopped, conversationID: conversationID)
        }
        syncAskBadge()
        if let store { persistChatIfNeeded(conversationID: conversationID, store: store) }
    }

    private static func finishInterruptedTools(messages: inout [ChatMessage]) {
        for index in messages.indices {
            for toolIndex in messages[index].toolCalls.indices where messages[index].toolCalls[toolIndex].isRunning {
                messages[index].toolCalls[toolIndex].isRunning = false
            }
        }
    }

    func startPersistentClaude() async {
        guard agentKind == .claude, let bridge else { return }
        let convID = selectedConversationID
        let conversation = convID.flatMap { store?.conversation(id: $0) }
        // Scheme A: do not start a blank Claude process for a fork that has not bound yet.
        // The first send launches with `--fork-session`. Starting here would make that send
        // see a live process and skip the fork.
        if conversation?.magpieModelID != nil || conversation?.forkPending == true {
            bridgeIsStarted = false
            return
        }
        let workdir = remotePath
        let resumeID = conversation?.claudeSessionID
        let modelID = conversation?.modelID
        let effort = conversation?.thinkingEffort
        let permissionMode = conversation?.effectivePermissionMode ?? .fullAccess
        // 对话回退用：一次性消费，只作用在这次拉起上。「回到某处」之后正常重启就回到
        // 普通 resume，否则每次重连都会把之后累积的对话再截掉一遍。
        let anchor = pendingResumeAnchor
        pendingResumeAnchor = nil
        do {
            try await bridge.start(
                workdir: workdir, resumeSessionID: resumeID, resumeAnchor: anchor, modelID: modelID, effort: effort, permissionMode: permissionMode
            ) { [weak self] event in
                await MainActor.run {
                    self?.handle(event, conversationID: convID)
                }
            }
            guard !Task.isCancelled, selectedConversationID == convID else { return }
            bridgeIsStarted = true
        } catch {
            guard !Task.isCancelled, !(error is CancellationError), selectedConversationID == convID else { return }
            // 停止失败不是恢复失败，不能丢掉仍然有效的 session id。
            if let stopError = await bridge.stopError {
                appendSystem("停止旧 Agent 失败，请重试停止：\(stopError)", isError: true)
                bridgeIsStarted = false
                return
            }
            // 只有 CLI 明确报告会话不存在才清空 ID；网络和普通启动错误不改变上下文。
            guard case AgentBridge.StartError.missingSession = error else {
                appendSystem("启动 Claude 流式会话失败: \(error.localizedDescription)", isError: true)
                bridgeIsStarted = false
                return
            }
            if let resumeID, !resumeID.isEmpty, let cid = convID, let store,
               var conv = store.conversation(id: cid) {
                conv.claudeSessionID = nil
                store.updateConversation(conv)
                do {
                    try await bridge.start(workdir: workdir, resumeAnchor: anchor, modelID: modelID, effort: effort, permissionMode: permissionMode) { [weak self] event in
                        await MainActor.run {
                            self?.handle(event, conversationID: convID)
                        }
                    }
                    guard !Task.isCancelled, selectedConversationID == convID else { return }
                    bridgeIsStarted = true
                    appendSystem("原 Claude 会话无法恢复（可能已清理），已开启新会话")
                } catch {
                    guard !Task.isCancelled, !(error is CancellationError), selectedConversationID == convID else { return }
                    appendSystem("启动 Claude 流式会话失败: \(error.localizedDescription)", isError: true)
                    bridgeIsStarted = false
                }
            } else {
                appendSystem("启动 Claude 流式会话失败: \(error.localizedDescription)", isError: true)
                bridgeIsStarted = false
            }
        }
        if bridgeIsStarted, let cid = convID {
            await persistClaudeSessionID(conversationID: cid, bridge: bridge)
        }
        saveWorkspaceIfNeeded()
    }

    /// 用户手动点刷新。失败要说出来——是他主动要求的动作，静默失败会让人以为按钮坏了。
    ///
    /// 刻意不看 `recapIsPending`：自动触发那次的通知可能永远等不到（见 `recapWaitTimeout`），
    /// 而此时界面上的刷新按钮正被转圈顶掉了。手动点击是用户最后的退路，必须能重发。
    func requestGrokRecap() async {
        guard agentKind == .grok else { return }
        guard let bridge, await bridge.persistentStarted else {
            appendSystem("Grok 会话未运行，先发一条消息再试", isError: true)
            return
        }
        await sendRecapRequest(on: bridge, reportErrors: true, force: true)
    }

    /// 切回对话时按需触发的那个。失败不报错——用户没要求这件事，一条「会话没跑」的红字
    /// 只会让人困惑（尤其是他刚从别的对话切回来，还没来得及发消息）。
    private func autoRequestGrokRecap(on bridge: AgentBridge) async {
        await sendRecapRequest(on: bridge, reportErrors: false, force: false)
    }

    /// 等 `session_recap` 通知的上限。
    ///
    /// `_x.ai/recap` 只是发出请求，正文靠另一条通知回来。若那条通知迟迟不来
    /// （远端会话中途结束、通知形状变了、进程被重拉），`recapIsPending` 会一直挂着，
    /// 界面就永远停在「正在生成摘要…」——刷新按钮同时被转圈取代，用户没有任何退路。
    /// 所以到点必须自己把等待状态收掉。
    private static let recapWaitTimeout = Duration.seconds(30)

    private func sendRecapRequest(on bridge: AgentBridge, reportErrors: Bool, force: Bool) async {
        if !force, recapIsPending { return }
        recapIsPending = true
        recapRequestGeneration += 1
        let generation = recapRequestGeneration
        do {
            try await bridge.requestGrokRecap()
        } catch {
            recapIsPending = false
            if reportErrors {
                appendSystem("生成摘要失败: \(error.localizedDescription)", isError: true)
            }
            return
        }
        // 这次请求只负责把等待状态挂上；通知到了会自己清掉（`.recap` / `.recapUnavailable`）。
        // 超过上限还没等到就放弃等待，让面板恢复成可重试的样子。
        Task { [weak self] in
            try? await Task.sleep(for: Self.recapWaitTimeout)
            guard let self, self.recapRequestGeneration == generation else { return }
            self.recapIsPending = false
            if reportErrors {
                self.appendSystem("生成摘要超时，远端没有返回结果", isError: true)
            }
        }
    }

    /// 切回对话时按需生成摘要。
    ///
    /// 为什么必须由我们触发：`auto:true` 的那份摘要属于 grok 的交互式 TUI（`xai-grok-pager`），
    /// 它的触发条件里带「窗口失焦」和 pager 自己的空闲计时器——headless ACP（我们用的
    /// `grok agent stdio`）根本没有 pager。实测聊 3 轮后干等 90 秒，一条 `session_recap` 都
    /// 不会来。所以「什么时候生成」只能由 KingAgent 判断，CLI 只提供按需生成那半个能力。
    ///
    /// 三条前提缺一不可：**会话就该在跑**（不为了一份摘要隐式拉起远端进程）、
    /// **摘要已过期**（落后于最后一条消息）、**当前确实切到了这个对话**。
    private func scheduleRecapIfStale(conversationID: UUID, store: HostStore) {
        guard let conv = store.conversation(id: conversationID),
              conv.agentKind == .grok else { return }
        // 摘要比最后一条消息旧，说明它反映的是切走之前的状态，该重新生成；从没生成过
        // （updatedAt == nil）也算过期。
        //
        // 用 < 而不是 <=：`updateConversation` 落盘时不重盖 updatedAt（发送时已经记过一次）。
        // 于是「切走 → 切回」这一来一回里两个时间戳可能精确相等，<= 会把没动过的对话判成过期，
        // 每次切回都白请求一次。
        guard let updatedAt = conv.recapUpdatedAt else {
            requestRecapWhenReady(conversationID: conversationID)
            return
        }
        guard updatedAt < conv.updatedAt else { return }
        requestRecapWhenReady(conversationID: conversationID)
    }

    /// 等持久会话起来再请求。切对话时 SSH 还在连，`bridge` 往往还没就绪；直接请求会失败。
    /// 只轮询很短一段时间，超时就放弃——摘要不值得为它挂一个长任务。
    private func requestRecapWhenReady(conversationID: UUID) {
        Task { [weak self] in
            for _ in 0..<20 {
                guard let self else { return }
                guard self.selectedConversationID == conversationID else { return }
                if let bridge = self.bridge, await bridge.persistentStarted {
                    await self.autoRequestGrokRecap(on: bridge)
                    return
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    /// History to inline when the remote CLI cannot fork. Drops the user row and the empty
    /// turn buffer that `performSendPrompt` just appended.
    private func forkReplayHistory() -> [ChatMessage] {
        var messages = chatMessages
        if let last = messages.last,
           last.role == .assistant,
           last.text.isEmpty,
           last.thinking.isEmpty,
           last.toolCalls.isEmpty,
           last.subagent == nil {
            messages.removeLast()
        }
        if messages.last?.role == .user {
            messages.removeLast()
        }
        return messages
    }

    private func noteFork(_ text: String, conversationID: UUID, isError: Bool) {
        if selectedConversationID == conversationID {
            appendSystem(text, isError: isError)
        } else if var snap = workspaces[conversationID] {
            snap.chatMessages.append(Self.makeSystemMessage(text, isError: isError))
            workspaces[conversationID] = snap
        }
    }

    /// Native fork failed. Keep the copied transcript and send it as text on a fresh session.
    private func markForkReplayed(conversationID: UUID, note: String) {
        guard var conv = store?.conversation(id: conversationID) else { return }
        conv.forkRemoteBinding = .replay
        conv.forkPending = true
        conv.forkNote = note
        conv.forkChildSessionID = nil
        conv.forkResumeAnchor = nil
        conv.forkSourceSessionID = nil
        store?.updateConversation(conv)
    }

    /// The remote id is now the child's. Clearing `forkPending` is what stops the next send
    /// from forking again. A missing id leaves the fork pending so the next send can retry.
    private func completeFork(conversationID: UUID, sessionID: String?) {
        guard var conv = store?.conversation(id: conversationID), conv.forkPending == true else { return }
        if conv.agentKind != .codex {
            guard let sessionID, !sessionID.isEmpty else { return }
            switch conv.agentKind {
            case .grok:
                if conv.grokSessionID?.isEmpty != false { conv.grokSessionID = sessionID }
            case .claude:
                conv.claudeSessionID = sessionID
            case .codex:
                break
            }
        }
        conv.forkPending = false
        if let binding = conv.forkRemoteBinding, binding != .replay {
            conv.forkNote = ConversationFork.settledNote(for: binding)
        }
        store?.updateConversation(conv)
    }

    /// Write the live Claude session id onto the conversation so a later restart can `--resume`.
    private func persistClaudeSessionID(conversationID: UUID, bridge: AgentBridge?) async {
        guard let store, let bridge else { return }
        guard let sid = await bridge.activeSessionId, !sid.isEmpty else { return }
        guard var conv = store.conversation(id: conversationID), conv.claudeSessionID != sid else {
            return
        }
        conv.claudeSessionID = sid
        store.updateConversation(conv)
    }

    /// Grok 的那份：ACP 会话 id 只活在内存里，不落盘就必然在重开后丢上下文。
    /// 与 claude 同一套写法，只是 `grokSessionID` 是独立字段——同一段对话换过 Agent，
    /// 两边各留各的 id，不互相覆盖。
    ///
    /// **已有 id 一律不回写。** 桥上的 id 只可能在两种情况下与库里不同：手上这段对话的会话
    /// 换了（不该发生），或写入的是另一段对话的 id（并发切对话时更危险）。两种都不该覆盖。
    private func persistGrokSessionID(conversationID: UUID, bridge: AgentBridge?) async {
        guard let store, let bridge else { return }
        guard let sid = await bridge.activeSessionId, !sid.isEmpty else { return }
        guard var conv = store.conversation(id: conversationID) else { return }
        // 空 → 写入（新对话的首次绑定）；非空 → 只在完全一致时无事发生，不一致就保留原值。
        if let existing = conv.grokSessionID, !existing.isEmpty { return }
        conv.grokSessionID = sid
        store.updateConversation(conv)
    }

    private func handle(_ event: RemoteAgentEvent, conversationID: UUID?) {
        guard let conversationID else { return }
        // 思考增量只改预览，不改消息。每来一块就整份快照并落盘，长思考会把主线程占满。
        if case .thinkingDelta(let text, let reset) = event {
            if conversationID == activeConversationID {
                noteAgentStillWorking()
                applyEventToLive(event)
            } else if var snap = workspaces[conversationID] {
                noteWorkspaceStillWorking(&snap, conversationID: conversationID)
                if reset {
                    snap.liveThinking = ""
                } else {
                    snap.liveThinking += text
                }
                workspaces[conversationID] = snap
            }
            return
        }
        // 只对当前活跃对话记账：锚点是「这条对话下一条用户消息的起点」，别的对话的 entry
        // 混进来就成了另一条链上的 uuid，截断会直接失败。
        if case .entryUUID(let uuid) = event, conversationID == activeConversationID {
            lastClaudeEntryUUID = uuid
            return
        }
        // `system/init` carries session_id — sync it once rather than per stream delta.
        if case .system = event {
            let targetBridge = conversationID == activeConversationID
                ? bridge
                : workspaces[conversationID]?.bridge
            let kind = store?.conversation(id: conversationID)?.agentKind
            Task {
                if kind == .grok {
                    await persistGrokSessionID(conversationID: conversationID, bridge: targetBridge)
                } else {
                    await persistClaudeSessionID(conversationID: conversationID, bridge: targetBridge)
                }
            }
        }
        if conversationID != activeConversationID {
            applyEventToWorkspace(event, conversationID: conversationID)
            noteAttention(event, conversationID: conversationID)
            return
        }
        applyEventToLive(event)
        saveWorkspaceIfNeeded()
        noteAttention(event, conversationID: conversationID)
        schedulePersistChat(conversationID: conversationID, immediate: Self.isTurnBoundary(event))
        // 这一轮 Agent 可能改过工作区，收尾时重读一次，面板的变更数才不会停在旧值。
        // 只在已经是仓库时重读：非仓库的项目不必每轮都去远端问一次。
        if Self.isTurnBoundary(event), case .ready? = gitState {
            Task { await refreshGit() }
        }
    }

    /// Persist at most once per `persistMinInterval` while a turn streams, with a trailing
    /// flush so the last delta still lands. Turn boundaries write immediately.
    private func schedulePersistChat(conversationID: UUID, immediate: Bool = false) {
        guard store != nil else { return }
        pendingPersistConversationID = conversationID
        if !immediate,
           let last = lastPersistAt,
           ContinuousClock.now - last < Self.persistMinInterval {
            persistFlushTask = persistFlushTask ?? Task { [weak self] in
                try? await Task.sleep(for: Self.persistMinInterval)
                guard !Task.isCancelled else { return }
                self?.flushPersistChat()
            }
            return
        }
        flushPersistChat()
    }

    private func flushPersistChat() {
        persistFlushTask?.cancel()
        persistFlushTask = nil
        guard let store, let id = pendingPersistConversationID else { return }
        lastPersistAt = ContinuousClock.now
        persistChatIfNeeded(conversationID: id, store: store)
    }

    private func cancelPendingPersist() {
        persistFlushTask?.cancel()
        persistFlushTask = nil
        pendingPersistConversationID = nil
        lastPersistAt = nil
    }

    /// `done`/`error` end the turn — nothing follows to trigger the trailing flush.
    private static func isTurnBoundary(_ event: RemoteAgentEvent) -> Bool {
        switch event {
        case .done, .error: return true
        default: return false
        }
    }

    /// 诊断行被误当成回合结束之后，工具和思考还在来。把这一轮重新打开，停止按钮才回得来。
    private func noteAgentStillWorking() {
        guard !turnDismissed else { return }
        guard Self.reopenInterruptedTurn(messages: &chatMessages) else { return }
        if turnStartedAt == nil {
            turnStartedAt = chatMessages.last(where: { $0.turnStartedAt != nil })?.turnStartedAt
        }
        if !isAgentBusy { isAgentBusy = true }
    }

    private func noteWorkspaceStillWorking(_ snap: inout ConversationWorkspace, conversationID: UUID) {
        guard !snap.turnDismissed else { return }
        guard Self.reopenInterruptedTurn(messages: &snap.chatMessages) else { return }
        if snap.turnStartedAt == nil {
            snap.turnStartedAt = snap.chatMessages.last(where: { $0.turnStartedAt != nil })?.turnStartedAt
        }
        if !snap.isAgentBusy {
            snap.isAgentBusy = true
            setBusy(true, conversationID: conversationID)
        }
    }

    /// 最近一轮被提前写上了结束时刻，而后面没有新的用户消息。清掉结束时刻。
    /// 没有可恢复的回合时返回 true，调用方仍应把对话标成忙（停止按钮依赖它）。
    private static func reopenInterruptedTurn(messages: inout [ChatMessage]) -> Bool {
        guard let index = messages.lastIndex(where: { $0.turnStartedAt != nil }) else { return true }
        if messages[index...].dropFirst().contains(where: { $0.role == .user }) { return false }
        guard messages[index].turnFinishedAt != nil else { return true }
        for i in index..<messages.count where messages[i].turnStartedAt != nil {
            messages[i].turnFinishedAt = nil
        }
        return true
    }

    private func applyEventToWorkspace(_ event: RemoteAgentEvent, conversationID: UUID) {
        if case .error(let text) = event, AgentNotice.looksLikeNotice(text) {
            applyEventToWorkspace(.system(text), conversationID: conversationID)
            return
        }
        var snap = workspaces[conversationID] ?? ConversationWorkspace(hostID: UUID(), projectID: UUID())
        switch event {
        case .assistantText, .thinking, .thinkingDelta, .textDelta, .toolStart, .toolEnd, .subagent, .ask, .approval:
            noteWorkspaceStillWorking(&snap, conversationID: conversationID)
        default:
            break
        }
        switch event {
        case .entryUUID:
            // 锚点只对当前活跃对话成立（见 `handle`），后台对话的事件到这里直接丢弃。
            return
        case .assistantText(let text):
            if snap.streamBuffer == nil {
                snap.streamBuffer = Self.makeTurnBuffer(Self.turnStart(in: snap.chatMessages), in: snap.chatMessages)
            }
            snap.streamBuffer?.text += text
            if let buf = snap.streamBuffer {
                Self.placeBuffer(buf, in: &snap.chatMessages)
            }
        case .thinking(let think):
            let newEpisode = snap.streamBuffer == nil || !(snap.streamBuffer?.text.isEmpty ?? true)
            if snap.streamBuffer == nil {
                snap.streamBuffer = Self.makeTurnBuffer(Self.turnStart(in: snap.chatMessages), in: snap.chatMessages)
            }
            if !(snap.streamBuffer?.thinking.isEmpty ?? true) { snap.streamBuffer?.thinking += "\n\n" }
            snap.streamBuffer?.thinking += think
            snap.liveThinking = Self.foldedThinking(snap.liveThinking, think, newEpisode: newEpisode)
        case .thinkingDelta:
            break
        case .textDelta(let d):
            applyEventToWorkspace(.assistantText(d), conversationID: conversationID)
            return
        case .toolStart(let id, let name, let input):
            Self.beginToolCall(
                id: id,
                name: name,
                input: input,
                turnStartedAt: Self.turnStart(in: snap.chatMessages),
                streamBuffer: &snap.streamBuffer,
                messages: &snap.chatMessages
            )
        case .toolEnd(let id, _, _, let output, _, let images):
            Self.applyToolEnd(id: id, output: output, images: images, to: &snap.chatMessages)
        case .subagent(let sub):
            Self.applySubagentEvent(
                sub,
                runs: &snap.subagents,
                streamBuffer: &snap.streamBuffer,
                messages: &snap.chatMessages
            )
        case .system(let s):
            if Self.shouldShowSystemMessage(s) {
                snap.chatMessages.append(Self.makeSystemMessage(s, isError: Self.systemLooksLikeError(s)))
            }
        case .error(let e):
            Self.publishStreamBuffer(streamBuffer: &snap.streamBuffer, messages: &snap.chatMessages)
            Self.finishRunningSubagents(
                runs: &snap.subagents,
                messages: &snap.chatMessages,
                status: .failed
            )
            let compact = Self.compactError(e)
            snap.chatMessages.append(ChatMessage(role: .system, text: compact, isError: true))
            snap.pendingPrompts = []
            Self.finishTurn(messages: &snap.chatMessages)
            snap.isAgentBusy = false
            setBusy(false, conversationID: conversationID)
        case .done:
            Self.publishStreamBuffer(streamBuffer: &snap.streamBuffer, messages: &snap.chatMessages)
            Self.finishRunningSubagents(
                runs: &snap.subagents,
                messages: &snap.chatMessages,
                status: .done
            )
            // A turn that ended cannot still be waiting on a question.
            snap.pendingPrompts = []
            Self.finishTurn(messages: &snap.chatMessages)
            snap.isAgentBusy = false
            setBusy(false, conversationID: conversationID)
        case .slashCommands(let names):
            snap.remoteSlashCommandNames = Self.visibleSlashCommands(names)
        case .contextUsage(let used, let total, let isEstimate):
            snap.contextUsage = ContextUsage(usedTokens: used, totalTokens: total, isEstimate: isEstimate)
        case .todoList(let items):
            snap.todos = items
        case .ask(let ask):
            snap.pendingPrompts.append(.question(ask))
        case .approval(let approval):
            snap.pendingPrompts.append(.approval(approval))
        case .approvalResolved(let id):
            snap.pendingPrompts.removeAll { $0.approvalID == id }
        case .recap(let summary):
            let now = Date()
            snap.recap = summary
            snap.recapUpdatedAt = now
            snap.chatMessages.append(Self.makeRecapMessage(summary, at: now))
        case .recapUnavailable:
            // 后台对话没有「等待中」这个界面状态，摘要本身也还是旧的，什么都不用做。
            break
        }
        workspaces[conversationID] = snap
        schedulePersistChat(conversationID: conversationID, immediate: Self.isTurnBoundary(event))
    }

    private static func visibleSlashCommands(_ names: [String]) -> [String] {
        names.filter { !$0.hasPrefix("__") && !$0.isEmpty }
    }

    private static func shouldShowSystemMessage(_ s: String) -> Bool {
        s.contains("API") || s.contains("重试") || s.contains("error") || s.contains("Error")
            || s.contains("失败") || s.contains("压缩") || s.contains("就绪")
            || AgentNotice.looksLikeNotice(s)
    }

    private static func systemLooksLikeError(_ s: String) -> Bool {
        s.contains("error") || s.contains("Error") || s.contains("失败")
    }

    private static func compactError(_ e: String) -> String {
        let compact = e
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("~~~~") && $0 != "Line |" }
            .prefix(3)
            .joined(separator: " · ")
        return compact.isEmpty ? e : compact
    }

    private func applyEventToLive(_ event: RemoteAgentEvent) {
        if case .error(let text) = event, AgentNotice.looksLikeNotice(text) {
            applyEventToLive(.system(text))
            return
        }
        switch event {
        case .assistantText, .thinking, .thinkingDelta, .textDelta, .toolStart, .toolEnd, .subagent, .ask, .approval:
            noteAgentStillWorking()
        default:
            break
        }
        switch event {
        case .entryUUID:
            // `handle` 已经消费掉活跃对话的锚点，走到这里说明没有需要展示的内容。
            return
        case .assistantText(let text):
            if let expected = suppressNextAssistantContaining {
                suppressNextAssistantContaining = nil
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !expected.isEmpty, trimmed.contains(expected) || expected.contains(trimmed) {
                    return
                }
            }
            if streamBuffer == nil { streamBuffer = Self.makeTurnBuffer(turnStartedAt, in: chatMessages) }
            streamBuffer?.text += text
            if let buf = streamBuffer {
                Self.placeBuffer(buf, in: &chatMessages)
            }
        case .thinking(let think):
            // 正文已经落在这块缓冲上，说明上一段思考结束了，这一段是新的。
            let newEpisode = streamBuffer == nil || !(streamBuffer?.text.isEmpty ?? true)
            if streamBuffer == nil { streamBuffer = Self.makeTurnBuffer(turnStartedAt, in: chatMessages) }
            if !(streamBuffer?.thinking.isEmpty ?? true) { streamBuffer?.thinking += "\n\n" }
            streamBuffer?.thinking += think
            // 预览只留最新这一段。Grok 的思考是一小块一小块来的，要接在当前这段后面；
            // Claude 随后会把整段再送一次，它覆盖掉增量，避免拼出两份。
            liveThinking = Self.foldedThinking(liveThinking, think, newEpisode: newEpisode)
        case .thinkingDelta(let text, let reset):
            if reset {
                liveThinking = ""
            } else {
                liveThinking += text
            }
        case .textDelta(let d):
            applyEventToLive(.assistantText(d))
        case .toolStart(let id, let name, let input):
            Self.beginToolCall(
                id: id,
                name: name,
                input: input,
                turnStartedAt: turnStartedAt,
                streamBuffer: &streamBuffer,
                messages: &chatMessages
            )
        case .toolEnd(let id, let name, let input, let output, _, let images):
            if !Self.applyToolEnd(id: id, output: output, images: images, to: &chatMessages) {
                var msg = ChatMessage(role: .assistant, text: "")
                msg.toolCalls = [
                    ToolCallRecord(
                        toolUseID: id,
                        name: name.isEmpty ? "tool" : name,
                        input: input,
                        output: String(output.prefix(4000)),
                        isRunning: false,
                        outputImages: images
                    ),
                ]
                chatMessages.append(msg)
            }
        case .subagent(let sub):
            Self.applySubagentEvent(sub, runs: &subagents, streamBuffer: &streamBuffer, messages: &chatMessages)
        case .system(let s):
            if s.contains("压缩") {
                showCompactTip(s, isError: Self.systemLooksLikeError(s))
                if let range = s.range(of: "压缩失败：") {
                    suppressNextAssistantContaining = String(s[range.upperBound...])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
            } else if Self.shouldShowSystemMessage(s) {
                appendSystem(s, isError: Self.systemLooksLikeError(s))
            }
        case .error(let e):
            flushStreamBuffer()
            Self.finishRunningSubagents(runs: &subagents, messages: &chatMessages, status: .failed)
            appendSystem(Self.compactError(e), isError: true)
            pendingPrompts = []
            compactTipID = nil
            Self.finishTurn(messages: &chatMessages)
            turnStartedAt = nil
            isAgentBusy = false
        case .done:
            flushStreamBuffer()
            Self.finishRunningSubagents(runs: &subagents, messages: &chatMessages, status: .done)
            // A turn that ended cannot still be waiting on a question.
            pendingPrompts = []
            compactTipID = nil
            Self.finishTurn(messages: &chatMessages)
            turnStartedAt = nil
            isAgentBusy = false
        case .slashCommands(let names):
            remoteSlashCommandNames = Self.visibleSlashCommands(names)
        case .contextUsage(let used, let total, let isEstimate):
            contextUsage = ContextUsage(usedTokens: used, totalTokens: total, isEstimate: isEstimate)
        case .todoList(let items):
            todos = items
        case .ask(let ask):
            pendingPrompts.append(.question(ask))
        case .approval(let approval):
            pendingPrompts.append(.approval(approval))
        case .approvalResolved(let id):
            pendingPrompts.removeAll { $0.approvalID == id }
        case .recap(let summary):
            let now = Date()
            recap = summary
            recapUpdatedAt = now
            recapIsPending = false
            // 追加为时间线上的一条消息：最新一条据此排在末尾，上一份就成了历史摘要。
            chatMessages.append(Self.makeRecapMessage(summary, at: now))
        case .recapUnavailable:
            recapIsPending = false
        }
    }

    /// 一条摘要消息。
    ///
    /// 角色取 `.tool` 而不是 `.assistant` 是有意的：正文折叠、工具卡归属、子代理文本拼接
    /// 那几处都按「最后一条 `.assistant` 消息就是当前 Agent 气泡」来定位，摘要要是也标
    /// `.assistant`，紧跟其后的思考、工具调用就会被写进摘要行里。`.tool` 没有任何解析器
    /// 会产生，界面靠 `isRecap` 而不是角色分派（`TranscriptRows` 先判 `isRecap`）。
    private static func makeRecapMessage(_ summary: String, at date: Date) -> ChatMessage {
        ChatMessage(
            role: .tool,
            text: summary,
            isRecap: true,
            recapUpdatedAt: date,
            createdAt: date
        )
    }

    private func flushStreamBuffer() {
        Self.publishStreamBuffer(streamBuffer: &streamBuffer, messages: &chatMessages)
    }

    /// 一个空 Agent 消息；回合尚未打点时带上本轮计时起点。
    ///
    /// 起点只挂在回合第一条上：中途 tip/notice 之后重建缓冲区若再打一份，界面会把前后
    /// 两段当成两个回合，画出两份「已处理」。
    ///
    /// 判据必须限定在**本轮**（最后一条用户消息之后）。扫整条会话的话，前面轮次留下的
    /// 起点会让本轮重建的缓冲区永远拿不到起点——「工具调用前先说过一句话」的回合就
    /// 会在界面上被切成两段，前一段被判成独立一轮。
    private static func makeTurnBuffer(_ startedAt: Date?, in messages: [ChatMessage]) -> ChatMessage {
        let afterLastUser = messages.lastIndex(where: { $0.role == .user }).map { $0 + 1 } ?? 0
        let turnAlreadyStamped = messages[afterLastUser...].contains { $0.turnStartedAt != nil }
        return ChatMessage(role: .assistant, text: "", turnStartedAt: turnAlreadyStamped ? nil : startedAt)
    }

    /// 把新到的一块思考折进预览。新的一段整段换上；同一段里的后续小块接在后面。
    /// 整段正文若已经以当前预览开头，说明这是增量的完整版，直接换上，不再拼一份。
    private static func foldedThinking(_ current: String, _ think: String, newEpisode: Bool) -> String {
        if newEpisode || current.isEmpty || think.hasPrefix(current) {
            return think
        }
        return current + think
    }

    /// 这一轮里最新的一段思考。缓冲上的是正在长的那一段；工具把它折进消息之后，
    /// 缓冲就空了，改从最后一条用户消息之后往回找。
    private static func latestEpisodeThinking(buffer: ChatMessage?, messages: [ChatMessage]) -> String {
        if let thinking = buffer?.thinking, !thinking.isEmpty {
            return thinking
        }
        let start = messages.lastIndex(where: { $0.role == .user }).map { $0 + 1 } ?? 0
        for message in messages[start...].reversed() where !message.thinking.isEmpty {
            return message.thinking
        }
        return ""
    }

    /// 后台对话的回合起点：它没有 workspace 级的 `turnStartedAt`，但一条回合总是紧跟在
    /// 用户消息之后开始，所以取最后一条用户消息的时刻即可（缺了用户消息就取当下）。
    private static func turnStart(in messages: [ChatMessage]) -> Date {
        messages.last(where: { $0.role == .user })?.createdAt ?? Date()
    }

    /// 回合结束：给所有还开着的回合写上完成时刻（正常只有一条），界面据此把「已处理 Ns」
    /// 定格。顺手把还没等到 `tool_result` 的工具收尾——用户中断或远端猝死时 CLI 不会补
    /// 结果，留着 `isRunning` 会在历史里永远挂「运行中」。
    ///
    /// 起点只由 `turnStartedAt` 记着；找不到就什么都不做——老会话读回来时本来就没有计时，
    /// 凭一个孤立的起点硬造一条空消息只会多出一个空气泡。
    private static func finishTurn(messages: inout [ChatMessage]) {
        for msgIdx in messages.indices {
            for runIdx in messages[msgIdx].toolCalls.indices
            where messages[msgIdx].toolCalls[runIdx].isRunning {
                messages[msgIdx].toolCalls[runIdx].isRunning = false
            }
        }
        let now = Date()
        for idx in messages.indices
        where messages[idx].turnStartedAt != nil && messages[idx].turnFinishedAt == nil {
            messages[idx].turnFinishedAt = now
        }
    }

    /// Attach a tool call to the current Agent message so tools stay inside the Agent turn.
    private static func attachToolStart(
        id: String,
        name: String,
        input: String,
        turnStartedAt: Date?,
        to messages: inout [ChatMessage]
    ) {
        if !id.isEmpty {
            for message in messages where message.role == .assistant && message.toolCalls.contains(where: { $0.toolUseID == id }) {
                return
            }
        }
        let record = ToolCallRecord(toolUseID: id, name: name, input: input, output: "", isRunning: true)
        if let last = messages.last, last.role == .assistant {
            messages[messages.count - 1].toolCalls.append(record)
        } else {
            var msg = makeTurnBuffer(turnStartedAt, in: messages)
            msg.toolCalls = [record]
            messages.append(msg)
        }
    }

    /// 缓冲区落盘：按身份找它自己那条，不看位置。
    ///
    /// 缓冲区在 `sendPrompt` 里就带着起点进了数组（「已处理 Ns」要从发送起跳）。此后
    /// notice / 「会话已就绪」这类系统消息会插在它和正文之间，正文到达时它已不是最后
    /// 一条。只认「最后一条」会把同一个对象又 append 一份，留下最初那份空副本——界面
    /// 就为一个没有正文的空回合再画一次「已处理」。
    private static func placeBuffer(_ buf: ChatMessage, in messages: inout [ChatMessage]) {
        if let idx = messages.lastIndex(where: { $0.id == buf.id }) {
            messages[idx] = buf
        } else {
            messages.append(buf)
        }
    }

    /// Visible text becomes its own Agent bubble; thinking-only buffers are folded into the previous Agent message.
    private static func publishStreamBuffer(streamBuffer: inout ChatMessage?, messages: inout [ChatMessage]) {
        guard let buf = streamBuffer else { return }
        streamBuffer = nil
        if !buf.text.isEmpty {
            placeBuffer(buf, in: &messages)
            return
        }
        guard !buf.thinking.isEmpty else { return }
        // Fold into the preceding Agent message when there is one; otherwise the turn
        // opened with thinking alone, so keep it on its own message rather than dropping
        // it — a dropped buffer loses the reasoning with nothing left on screen.
        guard let lastIdx = messages.indices.last, messages[lastIdx].role == .assistant else {
            messages.append(buf)
            return
        }
        if messages[lastIdx].thinking.isEmpty {
            messages[lastIdx].thinking = buf.thinking
        } else {
            messages[lastIdx].thinking += "\n\n" + buf.thinking
        }
    }

    /// Tool calls attach to the Agent turn; thinking alone never opens a new bubble.
    private static func beginToolCall(
        id: String,
        name: String,
        input: String,
        turnStartedAt: Date?,
        streamBuffer: inout ChatMessage?,
        messages: inout [ChatMessage]
    ) {
        if let buf = streamBuffer, !buf.text.isEmpty {
            placeBuffer(buf, in: &messages)
            streamBuffer = nil
            attachToolStart(id: id, name: name, input: input, turnStartedAt: turnStartedAt, to: &messages)
            return
        }
        let pendingThinking = streamBuffer?.thinking ?? ""
        // 缓冲区被清掉时用它自身的起点，别把这一轮已经跑过的时间丢掉。
        let start = streamBuffer?.turnStartedAt ?? turnStartedAt
        streamBuffer = nil
        attachToolStart(id: id, name: name, input: input, turnStartedAt: start, to: &messages)
        guard !pendingThinking.isEmpty,
              let lastIdx = messages.indices.last,
              messages[lastIdx].role == .assistant else { return }
        if messages[lastIdx].thinking.isEmpty {
            messages[lastIdx].thinking = pendingThinking
        } else {
            messages[lastIdx].thinking += "\n\n" + pendingThinking
        }
    }

    /// Fill the tool call a result names. Returns whether a match was found.
    @discardableResult
    private static func applyToolEnd(
        id: String,
        output: String,
        images: [AttachedImage],
        to messages: inout [ChatMessage]
    ) -> Bool {
        let capped = String(output.prefix(4000))
        // An id-bearing result lands on the call that issued it, wherever it sits in the turn:
        // parallel calls finish out of order, so "the newest open one" is a wrong answer.
        if !id.isEmpty {
            for idx in messages.indices.reversed() where messages[idx].role == .assistant {
                guard let runIdx = messages[idx].toolCalls.lastIndex(where: { $0.toolUseID == id }) else {
                    continue
                }
                messages[idx].toolCalls[runIdx].output = capped
                messages[idx].toolCalls[runIdx].outputImages = images
                messages[idx].toolCalls[runIdx].isRunning = false
                return true
            }
        }
        guard let idx = messages.lastIndex(where: { $0.role == .assistant && !$0.toolCalls.isEmpty }) else {
            return false
        }
        var msg = messages[idx]
        if let runIdx = msg.toolCalls.lastIndex(where: \.isRunning) {
            msg.toolCalls[runIdx].output = capped
            msg.toolCalls[runIdx].outputImages = images
            msg.toolCalls[runIdx].isRunning = false
        } else if let lastIdx = msg.toolCalls.indices.last {
            msg.toolCalls[lastIdx].output = capped
            msg.toolCalls[lastIdx].outputImages = images
            msg.toolCalls[lastIdx].isRunning = false
        } else {
            return false
        }
        messages[idx] = msg
        return true
    }

    // MARK: - AskUserQuestion

    /// Record the answer to the question on screen and move on: to the next question of the
    /// same call, or back to the CLI once every one of them is answered. A second parked call
    /// then takes the panel.
    func answerAsk(_ answer: String) {
        guard case .question(var ask) = pendingPrompts.first, let current = ask.current else { return }
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        ask.answers[current.question] = trimmed
        guard ask.isLastQuestion else {
            // 必须推进到下一题：否则面板仍停在原题（.id(ask.index) 也不变），看起来像点选项没反应。
            ask.index += 1
            pendingPrompts[0] = .question(ask)
            saveWorkspaceIfNeeded()
            return
        }
        pendingPrompts.removeFirst()
        saveWorkspaceIfNeeded()
        syncAskBadge()
        let target = bridge
        Task { await target?.answerAsk(ask) }
    }

    /// Dismiss the call on screen without answering. Claude is told the user skipped it and
    /// decides for itself; a second parked call then takes the panel.
    func skipAsk() {
        guard let ask = pendingAsk else { return }
        pendingPrompts.removeFirst()
        saveWorkspaceIfNeeded()
        syncAskBadge()
        let target = bridge
        Task { await target?.skipAsk(requestID: ask.requestID) }
    }

    func answerApproval(id: UUID, option: Int) {
        guard pendingPrompts.first?.approvalID == id, let bridge else { return }
        Task { await bridge.answerApproval(id: id, option: option) }
    }

    // MARK: - Subagents

    /// A subagent's output goes into its own transcript, never into the parent turn. What the
    /// parent gets is a single card standing where the Task call was issued.
    private static func applySubagentEvent(
        _ event: SubagentEvent,
        runs: inout [SubagentRun],
        streamBuffer: inout ChatMessage?,
        messages: inout [ChatMessage]
    ) {
        switch event {
        case .started(let toolUseID, let name, let subagentType, let prompt):
            let run = SubagentRun(
                toolUseID: toolUseID,
                name: name,
                subagentType: subagentType,
                prompt: prompt
            )
            runs.append(run)
            // Whatever the agent said before spawning belongs above the card, so the live
            // buffer has to land first.
            publishStreamBuffer(streamBuffer: &streamBuffer, messages: &messages)
            var card = ChatMessage(role: .subagent, text: "")
            card.subagent = SubagentCard(runID: run.id, name: name, status: .running)
            messages.append(card)

        case .text(let toolUseID, let text):
            guard let idx = runs.firstIndex(where: { $0.toolUseID == toolUseID }) else { return }
            appendSubagentText(text, to: &runs[idx].messages)

        case .thinking(let toolUseID, let text):
            guard let idx = runs.firstIndex(where: { $0.toolUseID == toolUseID }) else { return }
            appendSubagentThinking(text, to: &runs[idx].messages)

        case .toolStart(let toolUseID, let toolCallID, let name, let input):
            guard let idx = runs.firstIndex(where: { $0.toolUseID == toolUseID }) else { return }
            attachToolStart(id: toolCallID, name: name, input: input, turnStartedAt: nil, to: &runs[idx].messages)

        case .toolEnd(let toolUseID, let toolCallID, let output, let images):
            guard let idx = runs.firstIndex(where: { $0.toolUseID == toolUseID }) else { return }
            applyToolEnd(id: toolCallID, output: output, images: images, to: &runs[idx].messages)

        case .finished(let toolUseID, let isError):
            guard let idx = runs.firstIndex(where: { $0.toolUseID == toolUseID }) else { return }
            let status: SubagentStatus = isError ? .failed : .done
            runs[idx].status = status
            runs[idx].finishedAt = Date()
            if status == .failed { finishInterruptedTools(messages: &runs[idx].messages) }
            setSubagentCardStatus(runID: runs[idx].id, status: status, in: &messages)
        }
    }

    /// Subagent text streams in pieces; consecutive pieces share one bubble until a tool call
    /// lands between them.
    private static func appendSubagentText(_ text: String, to messages: inout [ChatMessage]) {
        if let lastIdx = messages.indices.last,
           messages[lastIdx].role == .assistant,
           messages[lastIdx].toolCalls.isEmpty {
            messages[lastIdx].text += text
            return
        }
        messages.append(ChatMessage(role: .assistant, text: text))
    }

    private static func appendSubagentThinking(_ text: String, to messages: inout [ChatMessage]) {
        if let lastIdx = messages.indices.last,
           messages[lastIdx].role == .assistant,
           messages[lastIdx].toolCalls.isEmpty {
            if messages[lastIdx].thinking.isEmpty {
                messages[lastIdx].thinking = text
            } else {
                messages[lastIdx].thinking += "\n\n" + text
            }
            return
        }
        var msg = ChatMessage(role: .assistant, text: "")
        msg.thinking = text
        messages.append(msg)
    }

    /// Flip the inline card once its subagent reports back.
    private static func setSubagentCardStatus(
        runID: UUID,
        status: SubagentStatus,
        in messages: inout [ChatMessage]
    ) {
        guard let idx = messages.lastIndex(where: { $0.subagent?.runID == runID }) else { return }
        messages[idx].subagent?.status = status
    }

    /// A turn ending while a subagent is still open (stopped by the user, or the remote
    /// process died) must not leave its card spinning forever.
    private static func finishRunningSubagents(
        runs: inout [SubagentRun],
        messages: inout [ChatMessage],
        status: SubagentStatus
    ) {
        for idx in runs.indices where runs[idx].status == .running {
            runs[idx].status = status
            runs[idx].finishedAt = Date()
            if status == .failed { finishInterruptedTools(messages: &runs[idx].messages) }
            setSubagentCardStatus(runID: runs[idx].id, status: status, in: &messages)
        }
    }

    // MARK: - Files

    /// 非模态文件栏允许在请求期间切换对话，完成结果必须回到发起操作的工作区。
    private func updateFileWorkspace(conversationID: UUID?, update: (inout ConversationWorkspace) -> Void) {
        let isCurrent = conversationID == selectedConversationID
        guard var snapshot = isCurrent ? captureWorkspace() : conversationID.flatMap({ workspaces[$0] }) else {
            return
        }
        update(&snapshot)
        if isCurrent {
            files = snapshot.files
            editorText = snapshot.editorText
            editorOriginal = snapshot.editorOriginal
            fileError = snapshot.fileError
            saveWorkspaceIfNeeded()
        } else if let conversationID {
            workspaces[conversationID] = snapshot
        }
    }

    func refreshFiles() async {
        guard let fs = remoteFS else { return }
        let conversationID = selectedConversationID
        let path = remotePath
        fileError = nil
        do {
            let list = try await fs.listDirectory(path)
            updateFileWorkspace(conversationID: conversationID) { snapshot in
                guard snapshot.remotePath == path else { return }
                snapshot.files = list
                snapshot.fileError = nil
            }
        } catch {
            updateFileWorkspace(conversationID: conversationID) { snapshot in
                guard snapshot.remotePath == path else { return }
                snapshot.fileError = error.localizedDescription
                snapshot.files = []
            }
        }
    }

    func openFile(_ entry: RemoteFileEntry) async {
        guard let fs = remoteFS, !entry.isDirectory else { return }
        let conversationID = selectedConversationID
        selectedFilePath = entry.path
        fileError = nil
        do {
            let text = try await fs.readFile(entry.path)
            updateFileWorkspace(conversationID: conversationID) { snapshot in
                guard snapshot.selectedFilePath == entry.path else { return }
                snapshot.editorText = text
                snapshot.editorOriginal = text
                snapshot.fileError = nil
            }
        } catch {
            updateFileWorkspace(conversationID: conversationID) { snapshot in
                guard snapshot.selectedFilePath == entry.path else { return }
                snapshot.fileError = error.localizedDescription
                snapshot.editorText = ""
                snapshot.editorOriginal = ""
            }
        }
    }

    func saveFile() async {
        guard let fs = remoteFS, let path = selectedFilePath else { return }
        let conversationID = selectedConversationID
        let text = editorText
        fileError = nil
        do {
            try await fs.writeFile(path, content: text)
            updateFileWorkspace(conversationID: conversationID) { snapshot in
                guard snapshot.selectedFilePath == path else { return }
                snapshot.editorOriginal = text
                snapshot.fileError = nil
            }
        } catch {
            updateFileWorkspace(conversationID: conversationID) { snapshot in
                guard snapshot.selectedFilePath == path else { return }
                snapshot.fileError = error.localizedDescription
            }
        }
    }

    func enterDirectory(_ entry: RemoteFileEntry) {
        guard entry.isDirectory else { return }
        remotePath = entry.path
        Task { await refreshFiles() }
    }

    func goParent() {
        let ns = remotePath as NSString
        let parent = ns.deletingLastPathComponent
        if !parent.isEmpty {
            remotePath = parent
            Task { await refreshFiles() }
        }
    }

    // MARK: - 环境信息（远端 git）

    /// 读远端项目目录的 git 状态。git 命令本身不抛——「不是仓库」「没装 git」和命令
    /// 失败都要显示成面板上的一行说明，而不是一条错误气泡。
    ///
    /// 返回是否真读到（拿到连接与项目目录）：`refreshGitThrottled` 要据此决定这次刷新
    /// 算不算数。其余调用方不关心结果，忽略即可。
    @discardableResult
    func refreshGit() async -> Bool {
        guard let ssh, let path = await expandedProjectDirectory() else { return false }
        // 已有结果时保留旧值，避免每轮结束时面板数字闪一下 0。
        if gitState == nil { gitState = .loading }
        gitState = await RemoteGit(ssh: ssh).status(at: path)
        saveWorkspaceIfNeeded()
        return true
    }

    /// 界面事件触发的刷新（切回对话、面板重新出现）。远端工作区会被 Agent 和别的终端
    /// 改动，缓存值不能一直信；但每次切对话都真去问一趟，快速点几下就是连着几轮 SSH 往返。
    /// 所以这里按 `gitRefreshMinInterval` 压一道。
    ///
    /// 手动点面板上的 ↻ 走 `refreshGit()`：那一刻用户要的就是「现在是多少」，不该被节流。
    func refreshGitThrottled() async {
        // 同时到达的两次调用（切对话时 `selectConversation` 与面板的 onChange 各一次）
        // 在打时间戳之前就被上面挡住，所以节流窗口只需管「先后两次」。
        if gitRefreshInFlight { return }
        if let last = lastGitRefreshAt, ContinuousClock.now - last < Self.gitRefreshMinInterval {
            return
        }
        gitRefreshInFlight = true
        defer { gitRefreshInFlight = false }
        // 只有真读到东西才算数。没连上主机时 `refreshGit` 会直接返回，那时若也打上时间戳，
        // 接下来 10 秒的自动刷新全被压掉——而这段窗口正是刚连上、最该读一次的时候。
        guard await refreshGit() else { return }
        lastGitRefreshAt = ContinuousClock.now
    }

    /// 读分支列表。失败不抛给用户：菜单里显示空态，`gitState` 那边已经有原因。
    func loadBranches() async {
        guard let ssh, let path = await expandedProjectDirectory() else { return }
        branchError = nil
        let loaded = (try? await RemoteGit(ssh: ssh).branches(at: path)) ?? []
        branches = loaded
    }

    /// 切换（或新建并检出）分支。
    ///
    /// 只在工作区干净时放行：这个应用驱动的是远端 Agent，切分支时如果它正在改文件，
    /// stash / 强行切都会让 Agent 的上下文和工作区对不上。有改动就让用户先处理。
    func switchBranch(to branch: RemoteBranch, createNew: Bool = false, newName: String = "") async {
        guard !branchActionInFlight, !gitActionInFlight else { return }
        guard let ssh, let path = await expandedProjectDirectory() else {
            appendSystem("没有可用的远端项目目录", isError: true)
            return
        }

        if case .ready(let status) = gitState,
           status.hasStagedChanges || status.hasUnstagedChanges {
            branchError = "工作区有未提交的改动，请先提交后再切换分支"
            return
        }

        let target = createNew ? newName.trimmingCharacters(in: .whitespacesAndNewlines) : branch.name
        guard !target.isEmpty else { return }

        branchActionInFlight = true
        branchError = nil
        do {
            try await RemoteGit(ssh: ssh).checkout(at: path, branch: target, createNew: createNew)
            appendSystem(createNew ? "已创建并切换到分支 \(target)" : "已切换到分支 \(target)")
        } catch {
            branchError = Self.compactGitError(error.localizedDescription)
        }
        branchActionInFlight = false
        await refreshGit()
        await loadBranches()
        saveWorkspaceIfNeeded()
    }

    /// git 的错误是多行输出，塞进菜单只要第一句有用的就够。
    private static func compactGitError(_ raw: String) -> String {
        let lines = raw.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("~~~~") }
        return lines.prefix(3).joined(separator: " ")
    }

    /// 提交（可选一并推送）远端项目目录。
    func commitProject(message: String, includeUnstaged: Bool, alsoPush: Bool) async {
        let commitMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !commitMessage.isEmpty, let target = await beginGitAction() else { return }

        do {
            let git = RemoteGit(ssh: target.ssh)
            let summary = try await git.commit(
                at: target.path,
                message: commitMessage,
                includeUnstaged: includeUnstaged
            )
            let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { appendSystem(trimmed) }
            if alsoPush {
                try await git.push(at: target.path)
                appendSystem("已推送到远端")
            }
        } catch {
            appendSystem("Git 操作失败: \(error.localizedDescription)", isError: true)
        }
        await endGitAction()
    }

    func pushProject() async {
        guard let target = await beginGitAction() else { return }
        do {
            try await RemoteGit(ssh: target.ssh).push(at: target.path)
            appendSystem("已推送到远端")
        } catch {
            appendSystem("Git 操作失败: \(error.localizedDescription)", isError: true)
        }
        await endGitAction()
    }

    /// 取远端连接与项目绝对路径，并置上「进行中」；拿不到就返回 nil（已写系统消息）。
    private func beginGitAction() async -> (ssh: SSHClient, path: String)? {
        guard !gitActionInFlight else { return nil }
        guard let ssh, let path = await expandedProjectDirectory() else {
            appendSystem("没有可用的远端项目目录", isError: true)
            return nil
        }
        gitActionInFlight = true
        return (ssh, path)
    }

    private func endGitAction() async {
        gitActionInFlight = false
        await refreshGit()
        saveWorkspaceIfNeeded()
    }

    // MARK: - Quit

    /// 当前或后台对话里还有没退出的 Agent。给退出确认框用，不能去等 SSH。
    var hasRunningAgents: Bool {
        if isAgentBusy || isAgentStopping || bridgeIsStarted || !busyConversationIDs.isEmpty {
            return true
        }
        return workspaces.values.contains { $0.isAgentBusy || $0.isAgentStopping || $0.bridgeIsStarted }
    }

    /// 停掉全部远端 Agent，把对话写盘，再关掉 ControlMaster。
    /// 到点就返回：SSH 无响应时不能把退出挂死。没停掉的进程下次连接再按运行目录清。
    func shutdownForTermination(timeout: Duration = .seconds(20)) async {
        let completion = QuitCompletion()
        let work = Task { @MainActor in
            await self.stopAllAgentBridges()
            self.finishQuitBookkeeping()
            await self.closeControlMasters()
            completion.finish()
        }
        let limit = Task {
            try? await Task.sleep(for: timeout)
            completion.finish()
        }
        await completion.wait()
        limit.cancel()
        _ = work
    }

    /// 每个 SSH 连接只清一次。清的是 `~/.kingagent/runs` 里仍记着 pid 的上次运行，发生在 `--resume` 之前。
    func reapStaleRemoteRuns(client: SSHClient, conversationID: UUID) async {
        guard let notice = await client.reapStaleRuns() else { return }
        if activeConversationID == conversationID {
            appendSystem(notice.text, isError: notice.isError)
        } else if var snapshot = workspaces[conversationID] {
            snapshot.chatMessages.append(Self.makeSystemMessage(notice.text, isError: notice.isError))
            workspaces[conversationID] = snapshot
        }
        if let store {
            persistChatIfNeeded(conversationID: conversationID, store: store)
        }
    }

    private func stopAllAgentBridges() async {
        for entry in sendTasks.values {
            entry.task.cancel()
        }
        sendTasks.removeAll()
        let bridges = agentBridges()
        await withTaskGroup(of: Void.self) { group in
            for bridge in bridges {
                group.addTask {
                    _ = await bridge.stop()
                }
            }
        }
    }

    private func agentBridges() -> [AgentBridge] {
        var bridges: [AgentBridge] = []
        func append(_ bridge: AgentBridge?) {
            guard let bridge else { return }
            if bridges.contains(where: { $0 === bridge }) { return }
            bridges.append(bridge)
        }
        append(self.bridge)
        for snapshot in workspaces.values {
            append(snapshot.bridge)
        }
        return bridges
    }

    private func finishQuitBookkeeping() {
        isAgentStopping = false
        isAgentBusy = false
        bridgeIsStarted = false
        pendingPrompts = []
        recapIsPending = false
        flushStreamBuffer()
        Self.finishRunningSubagents(runs: &subagents, messages: &chatMessages, status: .failed)
        Self.finishTurn(messages: &chatMessages)
        turnStartedAt = nil
        liveThinking = ""
        for id in Array(workspaces.keys) {
            guard var snapshot = workspaces[id] else { continue }
            snapshot.isAgentBusy = false
            snapshot.isAgentStopping = false
            snapshot.bridgeIsStarted = false
            snapshot.pendingPrompts = []
            Self.publishStreamBuffer(streamBuffer: &snapshot.streamBuffer, messages: &snapshot.chatMessages)
            Self.finishRunningSubagents(runs: &snapshot.subagents, messages: &snapshot.chatMessages, status: .failed)
            Self.finishTurn(messages: &snapshot.chatMessages)
            snapshot.turnStartedAt = nil
            snapshot.liveThinking = ""
            workspaces[id] = snapshot
        }
        busyConversationIDs.removeAll()
        saveWorkspaceIfNeeded()
        if let store {
            var ids = Set(workspaces.keys)
            if let activeConversationID {
                ids.insert(activeConversationID)
            }
            for id in ids {
                persistChatIfNeeded(conversationID: id, store: store)
            }
        }
        flushPersistChat()
        // save() 只是防抖排队。退出进程马上结束，必须把脏正文同步写完。
        store?.flushPendingSave()
    }

    private func closeControlMasters() async {
        for snapshot in workspaces.values {
            snapshot.terminals.forEach { $0.stop() }
        }
        terminals.forEach { $0.stop() }
        var clients: [SSHClient] = []
        func append(_ client: SSHClient?) {
            guard let client else { return }
            if clients.contains(where: { $0 === client }) { return }
            clients.append(client)
        }
        for client in hostSSH.values {
            append(client)
        }
        append(ssh)
        for client in clients {
            await client.disconnect()
        }
    }

    /// 项目根目录的绝对路径。`remotePath` 是文件页当前浏览到的目录，可能是子目录，不能拿来跑 git。
    private func expandedProjectDirectory() async -> String? {
        guard let project = projectDirectory(), let fs = remoteFS else { return nil }
        return try? await fs.expandPath(project)
    }

    // MARK: - 完成 / 提问 / 出错

    /// 侧边栏该给这条对话画的标记。正在看的那条不画：提问面板和正文已经在眼前。
    func sidebarAttention(for conversationID: UUID) -> ConversationAttention? {
        guard conversationID != selectedConversationID else { return nil }
        if hasPendingAsk(conversationID) { return .ask }
        return conversationAttention[conversationID]
    }

    /// 完成、提问、出错。人正在看这条对话且应用在前台时只更新角标，不弹通知。
    private func noteAttention(_ event: RemoteAgentEvent, conversationID: UUID) {
        let kind: ConversationAttention
        let body: String
        switch event {
        case .done:
            kind = .done
            body = "这一轮已经完成"
        case .ask(let ask):
            kind = .ask
            let question = (ask.current?.question ?? ask.questions.first?.question ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            body = question.isEmpty ? "需要你回答一个问题" : question
        case .approval(let approval):
            kind = .ask
            body = "\(approval.agent.displayName) 请求操作审批"
        case .approvalResolved:
            if !hasPendingAsk(conversationID), conversationAttention[conversationID] == .ask {
                dropAttention(conversationID)
            }
            syncAskBadge()
            return
        case .error(let message):
            kind = .error
            body = Self.compactError(message)
        default:
            return
        }

        let selected = conversationID == selectedConversationID
        if selected {
            if conversationAttention[conversationID] != nil {
                conversationAttention[conversationID] = nil
            }
        } else if conversationAttention[conversationID] != kind {
            conversationAttention[conversationID] = kind
        }
        syncAskBadge()
        guard AgentNotifier.shouldNotify(
            conversationIsSelected: selected,
            appIsActive: AgentNotifier.hostIsActiveApp
        ) else { return }
        AgentNotifier.shared.notify(
            kind: kind,
            conversationID: conversationID,
            title: store?.conversation(id: conversationID)?.title ?? "KingAgent",
            body: body
        )
    }

    private func dropAttention(_ id: UUID) {
        if conversationAttention[id] != nil {
            conversationAttention[id] = nil
        }
        AgentNotifier.shared.withdraw(conversationID: id)
    }

    private func syncAskBadge() {
        AgentNotifier.shared.updateAskBadge(count: pendingAskCount())
    }

    private func pendingAskCount() -> Int {
        var count = 0
        var seen = Set<UUID>()
        if let id = activeConversationID {
            count += pendingPrompts.count
            seen.insert(id)
        }
        for (id, snap) in workspaces where !seen.contains(id) {
            count += snap.pendingPrompts.count
        }
        return count
    }

    private func hasPendingAsk(_ id: UUID) -> Bool {
        if id == activeConversationID { return !pendingPrompts.isEmpty }
        return workspaces[id]?.pendingPrompts.isEmpty == false
    }
}

/// 退出清理和超时共用一个出口。先到的放行，后到的忽略。
private final class QuitCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var finished = false

    func finish() {
        lock.lock()
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume()
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.lock.lock()
            if self.finished {
                self.lock.unlock()
                continuation.resume()
            } else {
                self.continuation = continuation
                self.lock.unlock()
            }
        }
    }
}
