import SwiftUI
import Combine

enum WorkspaceTab: String, CaseIterable, Identifiable {
    case agent = "Agent"
    case files = "文件"
    case terminal = "终端"
    case model = "模型"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .agent: return "bubble.left.and.bubble.right"
        case .files: return "folder"
        case .terminal: return "chevron.left.forwardslash.chevron.right"
        case .model: return "cpu"
        }
    }
}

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

/// Per-host workspace kept across sidebar switches so tabs/hosts don't drop live state.
struct HostWorkspaceSnapshot {
    var ssh: SSHClient? = nil
    var bridge: AgentBridge? = nil
    var remoteFS: RemoteFS? = nil
    var terminal: TerminalSession? = nil
    var status: ConnectionStatus = .idle
    var chatMessages: [ChatMessage] = []
    var composerText: String = ""
    var isAgentBusy = false
    var bridgeIsStarted = false
    var remotePath: String = "~"
    var files: [RemoteFileEntry] = []
    var selectedFilePath: String? = nil
    var editorText: String = ""
    var editorOriginal: String = ""
    var fileError: String? = nil
    var modelSnapshot: RemoteModelSnapshot? = nil
    var selectedModel: String = ""
    var modelStatus: String = ""
    var modelError: String? = nil
    var lastHostAgent: AgentKind? = nil
    var streamBuffer: ChatMessage? = nil
}

@MainActor
final class SessionController: ObservableObject {
    @Published var selectedHostID: UUID?
    @Published var status: ConnectionStatus = .idle
    @Published var activeTab: WorkspaceTab = .agent

    @Published var ssh: SSHClient?
    @Published var bridge: AgentBridge?
    @Published var remoteFS: RemoteFS?

    @Published var chatMessages: [ChatMessage] = []
    @Published var composerText: String = ""
    @Published var isAgentBusy = false

    @Published var remotePath: String = "~"
    @Published var files: [RemoteFileEntry] = []
    @Published var selectedFilePath: String?
    @Published var editorText: String = ""
    @Published var editorOriginal: String = ""
    @Published var fileError: String?

    @Published var modelSnapshot: RemoteModelSnapshot?
    @Published var selectedModel: String = ""
    @Published var modelStatus: String = ""
    @Published var modelError: String?

    @Published var terminal: TerminalSession?

    private var streamBuffer: ChatMessage?
    private var bridgeIsStarted = false
    private var lastHostAgent: AgentKind?
    private var workspaces: [UUID: HostWorkspaceSnapshot] = [:]
    private var connectingHostID: UUID?
    /// Host whose workspace is currently loaded (differs from selection during List updates).
    private var activeWorkspaceHostID: UUID?

    // MARK: - Host selection

    /// Switch active host. Preserves each host's connection + UI state.
    func selectHost(_ host: HostProfile?) {
        let newID = host?.id
        selectedHostID = newID

        if activeWorkspaceHostID == newID {
            if let host { lastHostAgent = host.agentKind }
            return
        }

        if let oldID = activeWorkspaceHostID {
            workspaces[oldID] = captureSnapshot()
        }
        activeWorkspaceHostID = newID

        guard let host else {
            applySnapshot(nil)
            return
        }

        lastHostAgent = host.agentKind
        if let snap = workspaces[host.id] {
            applySnapshot(snap)
            if snap.status == .connected, snap.ssh != nil {
                return
            }
            if snap.status != .connecting {
                Task { await connect(host: host) }
            }
        } else {
            applySnapshot(HostWorkspaceSnapshot(lastHostAgent: host.agentKind, remotePathDefault: host.remotePath))
            Task { await connect(host: host) }
        }
    }

    /// Called when a host profile is edited in place.
    func hostProfileUpdated(_ host: HostProfile) {
        lastHostAgent = host.agentKind
        if var snap = selectedHostID.flatMap({ workspaces[$0] }) {
            snap.lastHostAgent = host.agentKind
            if let id = selectedHostID { workspaces[id] = snap }
        }
    }

    func removeHostWorkspace(id: UUID) {
        let snap = workspaces.removeValue(forKey: id)
        if selectedHostID == id {
            selectedHostID = nil
            activeWorkspaceHostID = nil
            applySnapshot(nil)
        }
        if activeWorkspaceHostID == id {
            activeWorkspaceHostID = nil
        }
        Task {
            await snap?.bridge?.stop()
            await snap?.ssh?.disconnect()
            snap?.terminal?.stop()
        }
    }

    private func captureSnapshot() -> HostWorkspaceSnapshot {
        HostWorkspaceSnapshot(
            ssh: ssh,
            bridge: bridge,
            remoteFS: remoteFS,
            terminal: terminal,
            status: status,
            chatMessages: chatMessages,
            composerText: composerText,
            isAgentBusy: isAgentBusy,
            bridgeIsStarted: bridgeIsStarted,
            remotePath: remotePath,
            files: files,
            selectedFilePath: selectedFilePath,
            editorText: editorText,
            editorOriginal: editorOriginal,
            fileError: fileError,
            modelSnapshot: modelSnapshot,
            selectedModel: selectedModel,
            modelStatus: modelStatus,
            modelError: modelError,
            lastHostAgent: lastHostAgent,
            streamBuffer: streamBuffer
        )
    }

    private func applySnapshot(_ snap: HostWorkspaceSnapshot?) {
        let s = snap ?? HostWorkspaceSnapshot()
        ssh = s.ssh
        bridge = s.bridge
        remoteFS = s.remoteFS
        terminal = s.terminal
        status = s.status
        chatMessages = s.chatMessages
        composerText = s.composerText
        isAgentBusy = s.isAgentBusy
        bridgeIsStarted = s.bridgeIsStarted
        remotePath = s.remotePath
        files = s.files
        selectedFilePath = s.selectedFilePath
        editorText = s.editorText
        editorOriginal = s.editorOriginal
        fileError = s.fileError
        modelSnapshot = s.modelSnapshot
        selectedModel = s.selectedModel
        modelStatus = s.modelStatus
        modelError = s.modelError
        lastHostAgent = s.lastHostAgent
        streamBuffer = s.streamBuffer
    }

    // MARK: - Connect

    func connect(host: HostProfile) async {
        guard selectedHostID == host.id else { return }
        if connectingHostID == host.id { return }

        // Already connected on this host
        if status == .connected, ssh != nil {
            return
        }

        connectingHostID = host.id
        status = .connecting
        lastHostAgent = host.agentKind
        let client = SSHClient(profile: host)
        do {
            try await client.connect()
            guard selectedHostID == host.id else {
                await client.disconnect()
                connectingHostID = nil
                return
            }
            ssh = client
            bridge = AgentBridge(ssh: client, profile: host)
            remoteFS = RemoteFS(ssh: client, profile: host)
            // Ensure terminal tracks this connection's control socket.
            if let existing = terminal, existing.isRunning {
                // keep live PTY
            } else {
                terminal = TerminalSession(profile: host, controlPath: client.controlPath)
            }
            status = .connected
            appendSystem("已连接 \(host.displayTarget) · agent=\(host.agentKind.displayName)")

            if let fs = remoteFS, let expanded = try? await fs.expandPath(host.remotePath) {
                remotePath = expanded
            }
            await refreshFiles()
            await refreshModel()

            // Default to multi-turn stream for Claude — no extra button.
            if host.agentKind == .claude {
                await startPersistentClaude(host: host)
            }
        } catch {
            guard selectedHostID == host.id else {
                connectingHostID = nil
                return
            }
            status = .failed(error.localizedDescription)
            appendSystem("连接失败: \(error.localizedDescription)", isError: true)
        }
        if selectedHostID == host.id {
            connectingHostID = nil
            if let id = selectedHostID {
                workspaces[id] = captureSnapshot()
            }
        }
    }

    func disconnect() async {
        let oldBridge = bridge
        let oldSSH = ssh
        await oldBridge?.stop()
        await oldSSH?.disconnect()
        terminal?.stop()
        terminal = nil
        ssh = nil
        bridge = nil
        remoteFS = nil
        bridgeIsStarted = false
        status = .idle
        appendSystem("已断开连接")
        if let id = selectedHostID {
            workspaces[id] = captureSnapshot()
        }
    }

    // MARK: - Chat

    private func appendSystem(_ text: String, isError: Bool = false) {
        chatMessages.append(ChatMessage(role: .system, text: text, isError: isError))
    }

    func sendPrompt(_ text: String, host: HostProfile) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let bridge else { return }
        composerText = ""
        chatMessages.append(ChatMessage(role: .user, text: trimmed))
        isAgentBusy = true
        streamBuffer = ChatMessage(role: .assistant, text: "")

        let hostID = host.id
        let onEvent: @Sendable (RemoteAgentEvent) -> Void = { [weak self] event in
            Task { @MainActor in
                self?.handle(event, hostID: hostID)
            }
        }

        do {
            switch host.agentKind {
            case .claude:
                // Always prefer multi-turn stream; auto-restart if the process died.
                let alive = await bridge.processAlive
                if !bridgeIsStarted || !alive {
                    await startPersistentClaude(host: host)
                }
                let alive2 = await bridge.processAlive
                if bridgeIsStarted, alive2 {
                    do {
                        try await bridge.send(trimmed)
                        appendSystem("已发送，等待模型响应…")
                    } catch {
                        appendSystem("流式发送失败，改用单次调用：\(error.localizedDescription)", isError: true)
                        bridgeIsStarted = false
                        try await bridge.runOnce(prompt: trimmed, onEvent: onEvent)
                        isAgentBusy = false
                    }
                } else {
                    appendSystem("流式会话不可用，使用单次调用", isError: true)
                    try await bridge.runOnce(prompt: trimmed, onEvent: onEvent)
                    isAgentBusy = false
                }
            case .grok, .codex, .shell:
                try await bridge.runOnce(prompt: trimmed, onEvent: onEvent)
                isAgentBusy = false
            }
        } catch {
            appendSystem("发送失败: \(error.localizedDescription)", isError: true)
            isAgentBusy = false
            flushStreamBuffer()
        }
        if let id = selectedHostID {
            workspaces[id] = captureSnapshot()
        }
    }

    func startPersistentClaude(host: HostProfile) async {
        guard host.agentKind == .claude, let bridge else { return }
        let hostID = host.id
        do {
            try await bridge.start { [weak self] event in
                Task { @MainActor in
                    self?.handle(event, hostID: hostID)
                }
            }
            bridgeIsStarted = true
            appendSystem("Claude 流式会话已启动（支持多轮）")
        } catch {
            appendSystem("启动 Claude 流式会话失败: \(error.localizedDescription)", isError: true)
            bridgeIsStarted = false
        }
        if let id = selectedHostID {
            workspaces[id] = captureSnapshot()
        }
    }

    private func handle(_ event: RemoteAgentEvent, hostID: UUID) {
        // Events from a host that is no longer on screen go into that host's stored workspace.
        if hostID != activeWorkspaceHostID {
            applyEventToWorkspace(event, hostID: hostID)
            return
        }
        applyEventToLive(event)
    }

    private func applyEventToWorkspace(_ event: RemoteAgentEvent, hostID: UUID) {
        var snap = workspaces[hostID] ?? HostWorkspaceSnapshot()
        switch event {
        case .assistantText(let text):
            if snap.streamBuffer == nil {
                snap.streamBuffer = ChatMessage(role: .assistant, text: "")
            }
            snap.streamBuffer?.text += text
            if let buf = snap.streamBuffer {
                if let last = snap.chatMessages.last, last.role == .assistant, last.id == buf.id {
                    snap.chatMessages[snap.chatMessages.count - 1] = buf
                } else {
                    snap.chatMessages.append(buf)
                }
            }
        case .thinking(let think):
            if snap.streamBuffer == nil {
                snap.streamBuffer = ChatMessage(role: .assistant, text: "")
            }
            if !(snap.streamBuffer?.thinking.isEmpty ?? true) {
                snap.streamBuffer?.thinking += "\n\n"
            }
            snap.streamBuffer?.thinking += think
            if let buf = snap.streamBuffer {
                if let last = snap.chatMessages.last, last.role == .assistant, last.id == buf.id {
                    snap.chatMessages[snap.chatMessages.count - 1] = buf
                } else {
                    snap.chatMessages.append(buf)
                }
            }
        case .textDelta(let d):
            applyEventToWorkspace(.assistantText(d), hostID: hostID)
            return
        case .toolStart(let name, let input):
            if let buf = snap.streamBuffer, !buf.text.isEmpty || !buf.thinking.isEmpty {
                if let last = snap.chatMessages.last, last.id == buf.id {
                    snap.chatMessages[snap.chatMessages.count - 1] = buf
                } else {
                    snap.chatMessages.append(buf)
                }
            }
            snap.streamBuffer = nil
            var msg = ChatMessage(role: .tool, text: "调用工具 \(name)")
            msg.toolCalls = [ToolCallRecord(name: name, input: input, output: "", isRunning: true)]
            snap.chatMessages.append(msg)
        case .toolEnd(_, _, let output):
            if let idx = snap.chatMessages.lastIndex(where: { !$0.toolCalls.isEmpty }) {
                var msg = snap.chatMessages[idx]
                if !msg.toolCalls.isEmpty {
                    msg.toolCalls[msg.toolCalls.count - 1].output = String(output.prefix(4000))
                    msg.toolCalls[msg.toolCalls.count - 1].isRunning = false
                    snap.chatMessages[idx] = msg
                }
            }
        case .system(let s):
            if s.contains("API") || s.contains("重试") || s.contains("error") || s.contains("Error") || s.contains("失败") || s.contains("就绪") {
                snap.chatMessages.append(ChatMessage(role: .system, text: s))
            }
        case .error(let e):
            if let buf = snap.streamBuffer, !buf.text.isEmpty {
                snap.chatMessages.append(buf)
            }
            snap.streamBuffer = nil
            snap.chatMessages.append(ChatMessage(role: .system, text: e, isError: true))
            snap.isAgentBusy = false
        case .done:
            if let buf = snap.streamBuffer, !buf.text.isEmpty || !buf.thinking.isEmpty {
                if let last = snap.chatMessages.last, last.id == buf.id {
                    snap.chatMessages[snap.chatMessages.count - 1] = buf
                } else {
                    snap.chatMessages.append(buf)
                }
            }
            snap.streamBuffer = nil
            snap.isAgentBusy = false
        }
        workspaces[hostID] = snap
    }

    private func applyEventToLive(_ event: RemoteAgentEvent) {
        switch event {
        case .assistantText(let text):
            if streamBuffer == nil {
                streamBuffer = ChatMessage(role: .assistant, text: "")
            }
            streamBuffer?.text += text
            if let buf = streamBuffer {
                if let last = chatMessages.last, last.role == .assistant, last.id == buf.id {
                    chatMessages[chatMessages.count - 1] = buf
                } else {
                    chatMessages.append(buf)
                }
            }
        case .thinking(let think):
            if streamBuffer == nil {
                streamBuffer = ChatMessage(role: .assistant, text: "")
            }
            if !(streamBuffer?.thinking.isEmpty ?? true) {
                streamBuffer?.thinking += "\n\n"
            }
            streamBuffer?.thinking += think
            if let buf = streamBuffer {
                if let last = chatMessages.last, last.role == .assistant, last.id == buf.id {
                    chatMessages[chatMessages.count - 1] = buf
                } else {
                    chatMessages.append(buf)
                }
            }
        case .textDelta(let d):
            applyEventToLive(.assistantText(d))
        case .toolStart(let name, let input):
            flushStreamBuffer()
            var msg = ChatMessage(role: .tool, text: "调用工具 \(name)")
            msg.toolCalls = [ToolCallRecord(name: name, input: input, output: "", isRunning: true)]
            chatMessages.append(msg)
        case .toolEnd(let name, _, let output):
            if let idx = chatMessages.lastIndex(where: { !$0.toolCalls.isEmpty }) {
                var msg = chatMessages[idx]
                if !msg.toolCalls.isEmpty {
                    msg.toolCalls[msg.toolCalls.count - 1].output = String(output.prefix(4000))
                    msg.toolCalls[msg.toolCalls.count - 1].isRunning = false
                    chatMessages[idx] = msg
                }
            } else {
                var msg = ChatMessage(role: .tool, text: "工具结果 \(name)")
                msg.toolCalls = [ToolCallRecord(name: name, input: "", output: String(output.prefix(4000)), isRunning: false)]
                chatMessages.append(msg)
            }
        case .system(let s):
            if s.contains("API")
                || s.contains("重试")
                || s.contains("error")
                || s.contains("Error")
                || s.contains("失败")
                || s.contains("就绪") {
                appendSystem(s)
            }
        case .error(let e):
            flushStreamBuffer()
            appendSystem(e, isError: true)
            isAgentBusy = false
        case .done:
            flushStreamBuffer()
            isAgentBusy = false
        }
    }

    private func flushStreamBuffer() {
        if let buf = streamBuffer, !buf.text.isEmpty {
            if let last = chatMessages.last, last.id == buf.id {
                chatMessages[chatMessages.count - 1] = buf
            } else {
                chatMessages.append(buf)
            }
        }
        streamBuffer = nil
    }

    // MARK: - Files

    func refreshFiles() async {
        guard let fs = remoteFS else { return }
        fileError = nil
        do {
            let list = try await fs.listDirectory(remotePath)
            files = list
        } catch {
            fileError = error.localizedDescription
            files = []
        }
        if let id = selectedHostID {
            workspaces[id] = captureSnapshot()
        }
    }

    func openFile(_ entry: RemoteFileEntry) async {
        guard let fs = remoteFS, !entry.isDirectory else { return }
        selectedFilePath = entry.path
        fileError = nil
        do {
            let text = try await fs.readFile(entry.path)
            editorText = text
            editorOriginal = text
        } catch {
            fileError = error.localizedDescription
            editorText = ""
            editorOriginal = ""
        }
        if let id = selectedHostID {
            workspaces[id] = captureSnapshot()
        }
    }

    func saveFile() async {
        guard let fs = remoteFS, let path = selectedFilePath else { return }
        fileError = nil
        do {
            try await fs.writeFile(path, content: editorText)
            editorOriginal = editorText
        } catch {
            fileError = error.localizedDescription
        }
        if let id = selectedHostID {
            workspaces[id] = captureSnapshot()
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

    // MARK: - Model

    func refreshModel() async {
        guard let ssh, let hostAgent = lastHostAgent else { return }
        modelError = nil
        modelStatus = "读取远程配置…"
        let service = ModelConfigService(ssh: ssh, profile: hostAgent)
        do {
            let snap = try await service.loadSnapshot()
            modelSnapshot = snap
            selectedModel = snap.currentModel
            modelStatus = snap.currentModel.isEmpty ? "未检测到模型配置" : "当前: \(snap.currentModel)"
        } catch {
            modelError = error.localizedDescription
            modelStatus = "读取失败"
        }
        if let id = selectedHostID {
            workspaces[id] = captureSnapshot()
        }
    }

    func applyRemoteModel() async {
        guard let ssh, let hostAgent = lastHostAgent else { return }
        let model = selectedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { return }
        modelError = nil
        modelStatus = "写入远程配置…"
        let service = ModelConfigService(ssh: ssh, profile: hostAgent)
        do {
            try await service.applyModel(model)
            modelStatus = "已应用: \(model)"
            await refreshModel()
        } catch {
            modelError = error.localizedDescription
            modelStatus = "应用失败"
        }
    }

    func rememberAgent(_ kind: AgentKind) {
        lastHostAgent = kind
    }
}

private extension HostWorkspaceSnapshot {
    init(lastHostAgent: AgentKind?, remotePathDefault: String) {
        self.init()
        self.lastHostAgent = lastHostAgent
        self.remotePath = remotePathDefault
    }
}
