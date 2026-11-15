import Foundation
import Darwin

enum SSHError: Error {
    case notConnected(String)
    case processFailed(String)
    case timeout
    case commandFailed(exit: Int32, stderr: String)
}

/// Keep the real bridge, command builders and pipe handling; replace only the SSH transport.
actor SSHClient {
    var shellKind: RemoteShellKind = .unix
    let fixture: URL
    let controlPath = "unused"
    var osKind: RemoteOSKind? = .macOS
    private var processes: [Process] = []
    var failNextRun = false
    var launchDelay: Duration = .zero
    var powershellInterpreter: String?

    init(fixture: URL) { self.fixture = fixture }
    init(profile: HostProfile) { self.fixture = URL(fileURLWithPath: profile.remotePath) }
    func connect() throws {}
    func disconnect() {}
    func uploadFile(localPath: String, remotePath: String) throws {}

    func makeExecProcess(_ command: String, cwd: String? = nil, forceTTY: Bool = false) async throws -> Process {
        if launchDelay != .zero { try await Task.sleep(for: launchDelay) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: powershellInterpreter ?? "/bin/bash")
        process.arguments = powershellInterpreter == nil ? ["-c", command] : ["-NoLogo", "-NoProfile", "-Command", command]
        process.environment = ProcessInfo.processInfo.environment.merging([
            "PATH": fixture.path + ":" + (ProcessInfo.processInfo.environment["PATH"] ?? ""),
            "TMPDIR": fixture.path,
        ]) { _, new in new }
        processes.append(process)
        return process
    }

    @discardableResult
    func run(_ command: String, cwd: String? = nil, timeout: TimeInterval? = 60) async throws -> String {
        if failNextRun {
            failNextRun = false
            throw SSHError.processFailed("模拟停止命令失败")
        }
        let process = try await makeExecProcess(command, cwd: cwd)
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationStatus != 0 { throw SSHError.processFailed("fixture command failed") }
        return String(decoding: data, as: UTF8.self)
    }

    func cleanup() {
        for process in processes where process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }

    func setFailNextRun() { failNextRun = true }
    func setLaunchDelay(_ value: Duration) { launchDelay = value }
    func usePowerShell(_ interpreter: String) {
        powershellInterpreter = interpreter
        shellKind = .powershell
    }
}

actor EventRecorder {
    var texts: [String] = []
    func record(_ event: RemoteAgentEvent) {
        if case .assistantText(let text) = event { texts.append(text) }
    }
    var count: Int { texts.count }
}

@main
struct AgentStopHarness {
    static func main() async throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("ka-stop-\(UUID())")
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let script = """
        #!/usr/bin/python3
        import json, os, signal, subprocess, sys, threading, time, uuid
        kind = os.path.basename(sys.argv[0])
        open(\(String(reflecting: fixture.path)) + '/' + kind + '.starts', 'a').write('start\\n')
        failure = \(String(reflecting: fixture.path)) + '/claude-start-error'
        if kind == 'claude' and '--resume' in sys.argv and os.path.exists(failure):
            print(open(failure).read(), file=sys.stderr, flush=True)
            sys.exit(1)
        if kind == 'claude':
            while os.path.exists(\(String(reflecting: fixture.path)) + '/claude-init-gate'):
                time.sleep(0.01)
            sid = sys.argv[sys.argv.index('--resume') + 1] if '--resume' in sys.argv else str(uuid.uuid4())
            print(json.dumps({'type': 'system', 'subtype': 'init', 'session_id': sid,
                              'slash_commands': ['remote-only', '__internal', '']}), flush=True)
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        child = subprocess.Popen([sys.executable, '-c', 'import signal,time;signal.signal(signal.SIGTERM,signal.SIG_IGN);signal.signal(signal.SIGINT,signal.SIG_IGN);time.sleep(60)'])
        open(\(String(reflecting: fixture.path)) + '/' + kind + '.pids', 'w').write(json.dumps([os.getpid(), child.pid]))
        def emit():
            while True:
                print('still running', flush=True)
                time.sleep(0.03)
        if kind == 'codex':
            emit()
        for line in sys.stdin:
            msg = json.loads(line)
            method = msg.get('method')
            if kind == 'claude' or method == 'session/prompt':
                open(\(String(reflecting: fixture.path)) + '/' + kind + '.prompts', 'a').write('prompt\\n')
                threading.Thread(target=emit, daemon=True).start()
            elif method and method != 'session/cancel':
                result = {'sessionId': 'fixture-session'} if method == 'session/new' else {}
                print(json.dumps({'jsonrpc': '2.0', 'id': msg['id'], 'result': result}), flush=True)
        while True:
            time.sleep(0.1)
        """
        for kind in AgentKind.allCases {
            let cli = fixture.appendingPathComponent(kind.rawValue)
            try Data(script.utf8).write(to: cli)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        }
        let ssh = SSHClient(fixture: fixture)
        let profile = HostProfile(name: "test", host: "unused", user: "test", remotePath: fixture.path)
        for kind in AgentKind.allCases {
            let bridge = AgentBridge(ssh: ssh, profile: profile, agentKind: kind)
            // 第二轮验证停止后可重新发送，旧进程不能影响新进程。
            for round in 0..<2 {
                try await verifyStop(bridge: bridge, ssh: ssh, kind: kind, fixture: fixture, simulateFailure: round == 1)
            }
        }

        let bridge = AgentBridge(ssh: ssh, profile: profile, agentKind: .claude)
        let starting = Task { try await bridge.start { _ in } }
        try await Task.sleep(for: .milliseconds(180))
        starting.cancel()
        _ = await bridge.stop()
        do {
            try await starting.value
            fatalError("取消启动后不应成功返回")
        } catch is CancellationError { }
        try assertNoProcesses(kind: .claude, fixture: fixture)
        print("PASS: 启动期间停止，不会复活会话")

        // 取消命令先于远端启动到达：迟到的启动必须被远端取消标记拦截。
        let token = UUID()
        let marker = fixture.appendingPathComponent("should-not-exist")
        _ = try await ssh.run(RemoteAgentProcess.stopCommand(id: token, kind: .unix))
        _ = try await ssh.run(RemoteAgentProcess.launchCommand("touch \(ShellQuoting.quote(marker.path))", id: token, kind: .unix))
        precondition(!FileManager.default.fileExists(atPath: marker.path))
        print("PASS: 停止先于启动到达，不会产生新任务")

        await ssh.setLaunchDelay(.milliseconds(150))
        let delayedBridge = AgentBridge(ssh: ssh, profile: profile, agentKind: .codex)
        let delayedStart = Task { try await delayedBridge.runOnce(prompt: "test") { _ in } }
        try await Task.sleep(for: .milliseconds(20))
        _ = await delayedBridge.stop()
        do {
            try await delayedStart.value
            fatalError("迟到的启动不应成功返回")
        } catch is CancellationError { }
        await ssh.setLaunchDelay(.zero)
        print("PASS: 创建 SSH 进程期间停止，不会启动 Agent")

        try await verifyControllerStop(ssh: ssh, profile: profile, fixture: fixture)
        try await verifySwitchWhileStarting(ssh: ssh, profile: profile, fixture: fixture)
        try await verifyRestartAfterStopFailure(ssh: ssh, profile: profile, fixture: fixture)
        try await verifyResumeAfterStop(ssh: ssh, profile: profile, fixture: fixture)
        try await verifySlashCommandWorkspaces(ssh: ssh, profile: profile, fixture: fixture)

        if let interpreter = ProcessInfo.processInfo.environment["KINGAGENT_TEST_POWERSHELL"] {
            // 模拟 Windows Store 的假 python：能找到、返回 0，但完全不执行代码。
            let alias = fixture.appendingPathComponent("python")
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: alias)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: alias.path)
            await ssh.usePowerShell(interpreter)
            let powershellBridge = AgentBridge(ssh: ssh, profile: profile, agentKind: .codex)
            try await verifyStop(bridge: powershellBridge, ssh: ssh, kind: .codex, fixture: fixture)
            print("PASS: PowerShell 命令引用正确，跳过假 python 解释器")
        }

        await ssh.cleanup()
    }

    @MainActor
    static func verifyControllerStop(ssh: SSHClient, profile: HostProfile, fixture: URL) async throws {
        let controller = SessionController()
        controller.selectedConversationID = UUID()
        controller.remotePath = fixture.path
        controller.ssh = ssh
        let bridge = AgentBridge(ssh: ssh, profile: profile, agentKind: .claude)
        controller.bridge = bridge
        let startsURL = fixture.appendingPathComponent("claude.starts")
        let starts = try String(contentsOf: startsURL, encoding: .utf8).count
        let send = Task { await controller.sendPrompt("test") }
        for _ in 0..<100 {
            if try String(contentsOf: startsURL, encoding: .utf8).count > starts { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        await controller.stopAgent()
        await send.value
        try await Task.sleep(for: .milliseconds(850))
        precondition(!controller.isAgentBusy && !controller.isAgentStopping)
        precondition(controller.chatMessages.last?.turnFinishedAt != nil)
        precondition(!controller.chatMessages.contains(where: { $0.isError }))
        let startsAfterStop = try String(contentsOf: startsURL, encoding: .utf8).count
        precondition(startsAfterStop == starts + "start\n".count)
        try assertNoProcesses(kind: .claude, fixture: fixture)
        print("PASS: SessionController 主动停止会取消发送，结束计时，不触发失败重试")

        controller.selectedConversationID = UUID()
        let outgoingBridge = AgentBridge(ssh: ssh, profile: profile, agentKind: .claude)
        controller.bridge = outgoingBridge
        let nextSend = Task { await controller.sendPrompt("test") }
        for _ in 0..<100 {
            if await outgoingBridge.processAlive { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let stopping = Task { await controller.stopAgent() }
        for _ in 0..<100 {
            if controller.isAgentStopping { break }
            await Task.yield()
        }
        // 模拟切到另一个正在运行的对话；旧停止操作不能结束新对话。
        controller.selectedConversationID = UUID()
        controller.bridge = nil
        controller.isAgentBusy = true
        let incoming = ChatMessage(role: .assistant, text: "新对话", turnStartedAt: Date())
        controller.chatMessages = [incoming]
        await stopping.value
        await nextSend.value
        precondition(controller.isAgentBusy)
        precondition(controller.chatMessages.count == 1 && controller.chatMessages[0].id == incoming.id)
        precondition(controller.chatMessages[0].turnFinishedAt == nil)
        print("PASS: 停止期间切换对话，不影响新对话状态")
    }

    @MainActor
    static func isolatedStore() -> HostStore {
        let directory = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"]!
        precondition(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first!.path.hasPrefix(directory), "测试不得使用真实应用数据")
        let store = HostStore()
        store.hosts = []
        store.projects = []
        store.conversations = []
        return store
    }

    @MainActor
    static func verifySwitchWhileStarting(ssh: SSHClient, profile: HostProfile, fixture: URL) async throws {
        let store = isolatedStore()
        let first = ConversationItem(hostID: profile.id, projectID: UUID(), title: "A", agentKind: .claude)
        let second = ConversationItem(hostID: profile.id, projectID: UUID(), title: "B", agentKind: .claude)
        store.conversations = [first, second]
        let controller = SessionController()
        controller.selectConversation(id: first.id, store: store)
        controller.remotePath = fixture.path
        controller.ssh = ssh
        let bridge = AgentBridge(ssh: ssh, profile: profile, agentKind: .claude)
        controller.bridge = bridge
        let promptsURL = fixture.appendingPathComponent("claude.prompts")
        let previous = (try? String(contentsOf: promptsURL, encoding: .utf8)) ?? ""
        let send = Task { await controller.sendPrompt("启动中切换") }
        for _ in 0..<100 {
            if await bridge.processAlive { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        controller.selectConversation(id: second.id, store: store)
        let incoming = ChatMessage(role: .assistant, text: "B 的消息")
        controller.chatMessages = [incoming]
        await send.value
        let prompts = (try? String(contentsOf: promptsURL, encoding: .utf8)) ?? ""
        let stopped = await bridge.stop()
        precondition(stopped)
        precondition(prompts.count > previous.count, "切换对话不能丢掉已经提交的消息")
        precondition(controller.chatMessages == [incoming], "启动结果不能写进新对话")
        print("PASS: 启动期间切换对话，原消息仍发送且新对话不受影响")
    }

    @MainActor
    static func verifyRestartAfterStopFailure(ssh: SSHClient, profile: HostProfile, fixture: URL) async throws {
        let store = isolatedStore()
        let sessionID = UUID().uuidString
        var conversation = ConversationItem(hostID: profile.id, projectID: UUID(), title: "A", agentKind: .claude)
        conversation.claudeSessionID = sessionID
        store.conversations = [conversation]
        let controller = SessionController()
        controller.selectConversation(id: conversation.id, store: store)
        controller.remotePath = fixture.path
        controller.ssh = ssh
        let bridge = AgentBridge(ssh: ssh, profile: profile, agentKind: .claude)
        try await bridge.start(resumeSessionID: sessionID, effort: "high") { _ in }
        controller.bridge = bridge
        await controller.startPersistentClaude()
        await ssh.setFailNextRun()
        await controller.sendPrompt("更换思考强度")
        let preserved = store.conversation(id: conversation.id)?.claudeSessionID == sessionID
        let canRetry = controller.isAgentBusy
        await controller.stopAgent()
        precondition(preserved, "停止失败不能清空有效的会话标识")
        precondition(canRetry, "停止失败必须保留停止重试入口")
        print("PASS: 自动重启前停止失败，保留会话标识与停止重试入口")
    }

    @MainActor
    static func verifyResumeAfterStop(ssh: SSHClient, profile: HostProfile, fixture: URL) async throws {
        let failure = fixture.appendingPathComponent("claude-start-error")
        defer { try? FileManager.default.removeItem(at: failure) }
        for missing in [true, false] {
            let store = isolatedStore()
            let sessionID = UUID().uuidString
            var conversation = ConversationItem(hostID: profile.id, projectID: UUID(), title: "A", agentKind: .claude)
            conversation.claudeSessionID = sessionID
            store.conversations = [conversation]
            let controller = SessionController()
            controller.selectConversation(id: conversation.id, store: store)
            controller.remotePath = fixture.path
            controller.ssh = ssh
            controller.bridge = AgentBridge(ssh: ssh, profile: profile, agentKind: .claude)
            await controller.startPersistentClaude()
            await controller.stopAgent()
            let message = missing ? "No conversation found with session ID: \(sessionID)" : "Network unavailable"
            try Data(message.utf8).write(to: failure)
            await controller.sendPrompt("停止后重发")
            let currentID = store.conversation(id: conversation.id)?.claudeSessionID
            let alive = await controller.bridge?.processAlive ?? false
            await controller.stopAgent()
            try FileManager.default.removeItem(at: failure)
            if missing {
                precondition(currentID != nil && currentID != sessionID && alive,
                             "确认会话失效后应开启新会话并发送消息")
                print("PASS: 停止后会话已失效，重发自动建立新会话")
            } else {
                precondition(currentID == sessionID && !alive, "普通启动错误不能清空原会话标识")
                print("PASS: 普通启动错误保留原会话标识，不静默切换上下文")
            }
        }
    }

    @MainActor
    static func verifySlashCommandWorkspaces(ssh: SSHClient, profile: HostProfile, fixture: URL) async throws {
        let store = isolatedStore()
        let project = ProjectItem(hostID: profile.id, name: "test", remotePath: fixture.path)
        let first = ConversationItem(hostID: profile.id, projectID: project.id, title: "A", agentKind: .claude)
        let second = ConversationItem(hostID: profile.id, projectID: project.id, title: "B", agentKind: .claude)
        let fresh = ConversationItem(hostID: UUID(), projectID: UUID(), title: "C", agentKind: .claude)
        store.conversations = [first, second, fresh]
        let controller = SessionController()
        controller.selectConversation(id: first.id, store: store)
        controller.remotePath = fixture.path
        controller.ssh = ssh
        let bridge = AgentBridge(ssh: ssh, profile: profile, agentKind: .claude)
        controller.bridge = bridge
        await controller.startPersistentClaude()
        precondition(controller.remoteSlashCommandNames == ["remote-only"], "前台命令必须过滤内部名称和空串")
        _ = await bridge.stop()
        controller.remoteSlashCommandNames = ["old-a"]

        let gate = fixture.appendingPathComponent("claude-init-gate")
        try Data().write(to: gate)
        defer { try? FileManager.default.removeItem(at: gate) }
        let starting = Task { await controller.startPersistentClaude() }
        for _ in 0..<100 {
            if await bridge.processAlive { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        controller.selectConversation(id: second.id, store: store)
        controller.remoteSlashCommandNames = ["only-b"]
        try FileManager.default.removeItem(at: gate)
        await starting.value
        precondition(controller.remoteSlashCommandNames == ["only-b"], "后台 init 不能覆盖前台命令")

        store.hosts = [profile]
        store.projects = [project]
        controller.selectConversation(id: first.id, store: store)
        precondition(controller.remoteSlashCommandNames == ["remote-only"], "切回后必须恢复后台更新的命令")
        controller.selectConversation(id: second.id, store: store)
        precondition(controller.remoteSlashCommandNames == ["only-b"], "不同对话的命令必须独立保存")
        controller.selectConversation(id: fresh.id, store: store)
        precondition(controller.remoteSlashCommandNames.isEmpty, "新对话不能继承其他对话的命令")
        _ = await bridge.stop()
        print("PASS: 远端命令按对话恢复，后台 init 正确归属且新对话不串用")
    }

    static func verifyStop(bridge: AgentBridge, ssh: SSHClient, kind: AgentKind, fixture: URL, simulateFailure: Bool = false) async throws {
        let events = EventRecorder()
        let task = Task {
            if kind == .codex {
                try await bridge.runOnce(prompt: "test") { await events.record($0) }
            } else {
                try await bridge.start { await events.record($0) }
                try await bridge.send("test")
            }
        }
        for _ in 0..<100 {
            if await events.count >= 2 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard await events.count >= 2 else { fatalError("fixture did not start") }
        // 失败必须可见，保留远端标识供重试。
        if simulateFailure {
            await ssh.setFailNextRun()
            let failedStop = await bridge.stop()
            let stopError = await bridge.stopError
            precondition(!failedStop && stopError != nil)
        }
        async let firstStop = bridge.stop()
        async let secondStop = bridge.stop()
        let results = await (firstStop, secondStop)
        precondition(results.0 && results.1)
        let countAtStop = await events.count
        try await Task.sleep(for: .milliseconds(180))
        let lateEvents = await events.count - countAtStop
        _ = try? await task.value
        try assertNoProcesses(kind: kind, fixture: fixture)
        precondition(lateEvents == 0)
        print("PASS: \(kind.rawValue) 停止并终止工具子进程，迟到输出 = \(lateEvents)" + (simulateFailure ? "，失败可重试" : ""))
    }

    static func assertNoProcesses(kind: AgentKind, fixture: URL) throws {
        let pids = try JSONDecoder().decode([Int32].self, from: Data(contentsOf: fixture.appendingPathComponent("\(kind.rawValue).pids")))
        for pid in pids {
            if kill(pid, 0) == 0 {
                // 孤儿僵尸已停止执行；macOS 由 launchd 异步回收。
                let probe = Process()
                probe.executableURL = URL(fileURLWithPath: "/bin/ps")
                probe.arguments = ["-p", String(pid), "-o", "stat="]
                let pipe = Pipe()
                probe.standardOutput = pipe
                try probe.run()
                let status = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                probe.waitUntilExit()
                if !status.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("Z") {
                    kill(pid, SIGKILL)
                    fatalError("停止后进程仍存活: \(pid)")
                }
            }
        }
    }
}
