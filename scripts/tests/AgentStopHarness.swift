import Foundation
import Darwin

enum StaleReapMode: Sendable {
    case skip
    case perform
    case fail(String)
}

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
    var failNextStop = false
    var launchDelay: Duration = .zero
    var powershellInterpreter: String?
    private(set) var disconnectCount = 0
    private var staleReapMode: StaleReapMode = .skip
    private var hangStop = false

    init(fixture: URL) { self.fixture = fixture }
    init(profile: HostProfile) { self.fixture = URL(fileURLWithPath: profile.remotePath) }
    func connect() throws {}
    func disconnect() { disconnectCount += 1 }

    func setStaleReapMode(_ mode: StaleReapMode) { staleReapMode = mode }
    func setHangStop(_ value: Bool) { hangStop = value }

    func reapStaleRuns() async -> StaleRunCleanup.Notice? {
        switch staleReapMode {
        case .skip:
            return nil
        case .fail(let reason):
            return StaleRunCleanup.failureNotice(reason)
        case .perform:
            do {
                let output = try await run(RemoteAgentProcess.reapCommand(kind: shellKind), timeout: 10)
                return StaleRunCleanup.notice(from: output)
            } catch {
                return StaleRunCleanup.failureNotice(error.localizedDescription)
            }
        }
    }

    var disconnectReason: String? { nil }
    func wasRecentlyAlive() -> Bool { true }
    func confirmAlive() async -> Bool { true }
    func reestablish() async throws {}
    func uploadFile(localPath: String, remotePath: String) throws {}

    func makeExecProcess(_ command: String, cwd: String? = nil, forceTTY: Bool = false) async throws -> Process {
        if launchDelay != .zero { try await Task.sleep(for: launchDelay) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: powershellInterpreter ?? "/bin/bash")
        process.arguments = powershellInterpreter == nil ? ["-c", command] : ["-NoLogo", "-NoProfile", "-Command", command]
        process.environment = ProcessInfo.processInfo.environment.merging([
            "PATH": fixture.path + ":" + (ProcessInfo.processInfo.environment["PATH"] ?? ""),
            "TMPDIR": fixture.path,
            "CLAUDE_CONFIG_DIR": fixture.appendingPathComponent("claude-config").path,
        ]) { _, new in new }
        processes.append(process)
        return process
    }

    @discardableResult
    func run(_ command: String, cwd: String? = nil, timeout: TimeInterval? = 60, input: Data? = nil) async throws -> String {
        if failNextStop, command.contains("'stop'") {
            failNextStop = false
            throw SSHError.processFailed("模拟停止命令失败")
        }
        if hangStop, command.contains("'stop'") {
            try await Task.sleep(for: .seconds(3))
            throw SSHError.timeout
        }
        let process = try await makeExecProcess(command, cwd: cwd)
        let pipe = Pipe()
        let stdin = input.map { _ in Pipe() }
        process.standardOutput = pipe
        process.standardInput = stdin ?? FileHandle.nullDevice
        try process.run()
        if let input, let writer = stdin?.fileHandleForWriting {
            try writer.write(contentsOf: input)
            try writer.close()
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationStatus != 0 { throw SSHError.processFailed("fixture command failed") }
        return String(decoding: data, as: UTF8.self)
    }

    func cleanup() {
        for process in processes where process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }

    func setFailNextStop() { failNextStop = true }
    func setLaunchDelay(_ value: Duration) { launchDelay = value }
    func usePowerShell(_ interpreter: String) {
        powershellInterpreter = interpreter
        shellKind = .powershell
    }
}

actor EventRecorder {
    var texts: [String] = []
    var errors: [String] = []
    func record(_ event: RemoteAgentEvent) {
        if case .assistantText(let text) = event { texts.append(text) }
        if case .error(let message) = event { errors.append(message) }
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
        with open(\(String(reflecting: fixture.path)) + '/' + kind + '.launch', 'w') as launch:
            json.dump(sys.argv[1:], launch)
        if kind == 'codex' and '--model' in sys.argv:
            unavailable = 'test/unavailable' in sys.argv
            print('选定模型不可用' if unavailable else 'tokens used', file=sys.stderr, flush=True)
            time.sleep(0.1)
            if unavailable:
                sys.exit(1)
            sys.exit(0)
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
            if kind == 'claude' and msg.get('type') == 'control_response':
                assert msg['response']['response']['updatedInput']['answers'] == {'继续吗？': '暂不'}
                print(line.strip(), flush=True)
                result = {'type': 'tool_result', 'tool_use_id': 'fixture-ask', 'content': '已收到答案'}
                print(json.dumps({'type': 'user', 'message': {'content': [result]}}), flush=True)
                print(json.dumps({'type': 'assistant', 'text': '已继续处理'}), flush=True)
                continue
            if kind == 'claude' or method == 'session/prompt':
                open(\(String(reflecting: fixture.path)) + '/' + kind + '.prompts', 'a').write('prompt\\n')
                if kind == 'claude' and 'test-ask-response' in line:
                    questions = [{'question': '继续吗？', 'header': '确认', 'options': [
                        {'label': '暂不', 'description': 'Error-check fixture'}
                    ]}]
                    tool = {'type': 'tool_use', 'id': 'fixture-ask', 'name': 'AskUserQuestion',
                            'input': {'questions': questions}}
                    print(json.dumps({'type': 'assistant', 'message': {'content': [tool]}}), flush=True)
                    print(json.dumps({'type': 'control_request', 'request_id': 'ask-request', 'request': {
                        'subtype': 'can_use_tool', 'tool_name': tool['name'], 'input': tool['input']
                    }}), flush=True)
                    continue
                if kind == 'claude' and 'test-unrecognized-model' in line:
                    notice = '[claude-code:unrecognized_model] {"model":"thinking-api/deepseek-v4.1-flash[1m]","query_source":"sdk"}'
                    print(notice, flush=True)
                    print(notice, file=sys.stderr, flush=True)
                    print(json.dumps({'type': 'result', 'subtype': 'error', 'error': notice}), flush=True)
                    tool = {'type': 'tool_use', 'id': 'fixture-status', 'name': 'Bash', 'input': {'command': 'git status'}}
                    print(json.dumps({'type': 'assistant', 'message': {'content': [tool]}}), flush=True)
                    print(json.dumps({'type': 'stream_event', 'event': {
                        'type': 'content_block_delta',
                        'delta': {'type': 'thinking_delta', 'thinking': '用户想查看当前项目的状态'}
                    }}), flush=True)
                    continue
                if kind == 'claude' and 'test-premature-done' in line:
                    print(json.dumps({'type': 'result', 'subtype': 'success', 'result': 'not really done'}), flush=True)
                    tool = {'type': 'tool_use', 'id': 'fixture-status', 'name': 'Bash', 'input': {'command': 'git status'}}
                    print(json.dumps({'type': 'assistant', 'message': {'content': [tool]}}), flush=True)
                    continue
                if kind == 'claude' and 'test-hook-warning' in line:
                    tool = {'type': 'tool_use', 'id': 'fixture-tool', 'name': 'Bash', 'input': {'command': 'sleep 60'}}
                    print(json.dumps({'type': 'assistant', 'message': {'content': [tool]}}), flush=True)
                    print("SessionEnd hook ['/missing/ahakeyconfig-agent' hook SessionEnd] failed: No such file or directory",
                          file=sys.stderr, flush=True)
                    print(json.dumps({'type': 'system', 'subtype': 'error',
                                      'error': 'Stop hook [missing-command] failed: command not found'}), flush=True)
                threading.Thread(target=emit, daemon=True).start()
            elif method and method != 'session/cancel':
                result = {'sessionId': 'fixture-session'} if method == 'session/new' else {}
                params = msg.get('params', {})
                if method == 'initialize':
                    result['_meta'] = {'modelState': {'availableModels': [
                        {'modelId': 'magpie/test/picked', '_meta': {'reasoningEffort': 'low'}}
                    ]}}
                if method == 'session/resume':
                    result = {'models': {'currentModelId': 'magpie/test/first'}}
                if method in ('session/resume', 'session/set_config_option'):
                    result['configOptions'] = [
                        {'id': 'reasoning_effort', 'currentValue': 'medium', 'options': [{'value': 'low'}, {'value': 'high'}]},
                    ]
                    if method == 'session/set_config_option':
                        with open(\(String(reflecting: fixture.path)) + '/grok.settings', 'a') as settings:
                            settings.write(json.dumps(params) + '\\n')
                print(json.dumps({'jsonrpc': '2.0', 'id': msg['id'], 'result': result}), flush=True)
        while True:
            time.sleep(0.1)
        """
        for kind in AgentKind.allCases { try writeExecutable(kind.rawValue, script, in: fixture) }
        try installMagpieFixtures(in: fixture)
        let ssh = SSHClient(fixture: fixture)
        let profile = HostProfile(name: "test", host: "unused", user: "test", remotePath: fixture.path)
        verifyCodexEventParsing()
        try await verifyClaudeAskResponse(ssh: ssh, profile: profile, fixture: fixture)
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
        try await verifyClaudeHookWarning(ssh: ssh, profile: profile, fixture: fixture)
        try await verifyClaudeUnrecognizedModel(ssh: ssh, profile: profile, fixture: fixture)
        try await verifyPrematureDoneReopens(ssh: ssh, profile: profile, fixture: fixture)
        verifyClaudeNoticeParsing()
        try await verifySwitchWhileStarting(ssh: ssh, profile: profile, fixture: fixture)
        try await verifyRestartAfterStopFailure(ssh: ssh, profile: profile, fixture: fixture)
        try await verifyResumeAfterStop(ssh: ssh, profile: profile, fixture: fixture)
        try await verifySlashCommandWorkspaces(ssh: ssh, profile: profile, fixture: fixture)
        try await verifyGrokMagpieReload(ssh: ssh, profile: profile, fixture: fixture)
        try await verifyChatModelLaunch(ssh: ssh, profile: profile, fixture: fixture)
        try await verifyCodexSandboxModes(ssh: ssh, profile: profile, fixture: fixture)
        try await verifyMagpieCommitMessage(ssh: ssh)

        try await verifyQuitStopsAgents(profile: profile, fixture: fixture)
        try await verifyStaleRunsBeforeResume(profile: profile, fixture: fixture)

        if let interpreter = ProcessInfo.processInfo.environment["KINGAGENT_TEST_POWERSHELL"] {
            // 模拟 Windows Store 的假 python：能找到、返回 0，但完全不执行代码。
            let alias = fixture.appendingPathComponent("python")
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: alias)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: alias.path)
            await ssh.usePowerShell(interpreter)
            let powershellBridge = AgentBridge(ssh: ssh, profile: profile, agentKind: .codex)
            try await verifyStop(bridge: powershellBridge, ssh: ssh, kind: .codex, fixture: fixture)
            try await verifyCodexModel(ssh: ssh, profile: profile, fixture: fixture)
            try await verifyCodexSandboxModes(ssh: ssh, profile: profile, fixture: fixture)
            try await verifyMagpieCommitMessage(ssh: ssh)
            print("PASS: PowerShell 命令引用正确，跳过假 python 解释器")
        }

        try await verifyCodexSandboxPersistence()
        await ssh.cleanup()
    }

    static func writeExecutable(_ name: String, _ source: String, in fixture: URL) throws {
        let cli = fixture.appendingPathComponent(name)
        try Data(source.utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
    }

    static func installMagpieFixtures(in fixture: URL) throws {
        let claudeConfig = fixture.appendingPathComponent("claude-config")
        try FileManager.default.createDirectory(at: claudeConfig, withIntermediateDirectories: false)
        try Data(#"{"model":"sonnet"}"#.utf8).write(to: claudeConfig.appendingPathComponent("settings.json"))
        try writeExecutable("magpie", """
        #!/usr/bin/python3
        import json, pathlib, sys
        if sys.argv[1:4] == ['agent', 'config', 'claude']:
            model = next(arg.removeprefix('--model=') for arg in sys.argv if arg.startswith('--model='))
            print(json.dumps({'model': model, 'files': [
                {'path': '.claude/settings.json', 'content': json.dumps({'model': model + '[1m]'})}
            ]}))
            raise SystemExit
        agent, field = sys.argv[1:]
        if agent == 'status':
            print('{"running":true,"url":"http://127.0.0.1:47321"}')
            raise SystemExit
        names = {'claude': 'Claude Code', 'grok': 'Grok Build', 'codex': 'Codex'}
        defaults = pathlib.Path(\(String(reflecting: fixture.path))) / (agent + '.magpie-' + field)
        print(names[agent], field, defaults.read_text().strip() if defaults.exists() else 'default')
        """, in: fixture)
        let curl = """
        #!/usr/bin/python3
        import json, sys
        args = sys.argv[1:]
        if args[-1] == 'http://127.0.0.1:47321/v1/models':
            agent = next(arg.removeprefix('Authorization: Bearer magpie-') for arg in args
                         if arg.startswith('Authorization: Bearer magpie-'))
            assert agent in ('claude', 'grok', 'codex')
            model = {'id': 'test/' + agent, 'display_name': 'Fixture ' + agent}
            if agent == 'grok':
                model['supported_reasoning_levels'] = [{'effort': level} for level in ['none', 'low', 'ultra']]
            else:
                model['reasoning_levels'] = ['none', 'low', 'high', 'ultra', 'high']
            print(json.dumps({'data': [model, {'id': 'test/' + agent}]}))
            raise SystemExit
        assert args[-1] == 'http://127.0.0.1:47321/v1/chat/completions', args[-1]
        assert 'Authorization: Bearer magpie-kingagent' in args
        assert args[args.index('--data-binary') + 1] == '@-'
        body = json.load(sys.stdin)
        assert "测试 '引号' 和 $(echo no)\\n第二行" in body['messages'][1]['content'], body
        assert body['stream'] is False and 'tools' not in body
        print(json.dumps({'choices': [{'message': {'content': 'fix: '+body['model']}}]}))
        """
        try writeExecutable("curl", curl, in: fixture)
        try writeExecutable("curl.exe", curl, in: fixture)
        for (agent, model) in [("claude", "test/claude[1m]"), ("grok", "magpie/test/first"), ("codex", "group/commit")] {
            try model.write(to: fixture.appendingPathComponent(agent + ".magpie-model"), atomically: true, encoding: .utf8)
        }
    }

    static func verifyMagpieCommitMessage(ssh: SSHClient) async throws {
        let generator = CommitMessageGenerator(ssh: ssh)
        let expected: [(AgentKind, String)] = [(.claude, "test/claude"), (.grok, "test/second"), (.codex, "group/commit")]
        for (agent, model) in expected {
            let title = try await generator.generate(digest: "测试 '引号' 和 $(echo no)\n第二行", agent: agent)
            precondition(title == "fix: " + model)
        }
        print("PASS: 三种 Agent 的提交信息使用 Magpie 当前模型和网关")
    }

    static func verifyGrokMagpieReload(ssh: SSHClient, profile: HostProfile, fixture: URL) async throws {
        let bridge = AgentBridge(ssh: ssh, profile: profile, agentKind: .grok)
        try await bridge.start(workdir: fixture.path) { _ in }
        let started = await bridge.activeSessionId
        precondition(started == "fixture-session")
        try "magpie/test/second".write(to: fixture.appendingPathComponent("grok.magpie-model"), atomically: true, encoding: .utf8)
        try "high".write(to: fixture.appendingPathComponent("grok.magpie-effort"), atomically: true, encoding: .utf8)
        try await bridge.start(workdir: fixture.path, reloadMagpie: true) { _ in }
        let resumed = await bridge.activeSessionId
        precondition(resumed == started)
        let settings = try String(contentsOf: fixture.appendingPathComponent("grok.settings"), encoding: .utf8)
        let updates = try settings.split(whereSeparator: \.isNewline).map {
            try JSONDecoder().decode([String: String].self, from: Data($0.utf8))
        }
        precondition(updates.contains { $0["configId"] == "model" && $0["value"] == "magpie/test/second" })
        precondition(updates.contains { $0["configId"] == "reasoning_effort" && $0["value"] == "high" })
        let stopped = await bridge.stop()
        precondition(stopped)
        print("PASS: Grok 按 Magpie 新模型和推理强度恢复原会话")
    }

    static func launchArguments(_ agent: AgentKind, in fixture: URL) throws -> [String] {
        try JSONDecoder().decode([String].self, from: Data(contentsOf: fixture.appendingPathComponent(agent.rawValue + ".launch")))
    }

    static func verifyCodexModel(ssh: SSHClient, profile: HostProfile, fixture: URL) async throws {
        let models = try await Magpie(ssh: ssh).models(for: .codex)
        precondition(models.map(\.id) == ["test/codex"] && models.first?.title == "Fixture codex")
        precondition(models.first?.efforts(for: .codex) == [.none, .low, .high, .ultra])
        let codex = AgentBridge(ssh: ssh, profile: profile, agentKind: .codex)
        let events = EventRecorder()
        try await codex.runOnce(prompt: "fixture", modelID: "test/codex", effort: .high) { await events.record($0) }
        let successErrors = await events.errors
        precondition(successErrors.isEmpty)
        let args = try launchArguments(.codex, in: fixture)
        precondition(args.contains("test/codex") && args.contains(#"model_provider="magpie""#))
        precondition(args.contains("--json"), "Codex 必须用 --json，否则工具调用只留在 stderr")
        precondition(args.contains(#"model_reasoning_effort="high""#))
        precondition(args.contains { $0.contains("http://127.0.0.1:47321/v1") })
        precondition(containsSequence(args, [
            "--sandbox", "workspace-write", "--ask-for-approval", "never", "-c",
            "sandbox_workspace_write.network_access=true",
        ]), "未指定档位时应使用项目内可写")
        try await codex.runOnce(prompt: "fixture", modelID: "test/unavailable") { await events.record($0) }
        let failureErrors = await events.errors
        precondition(failureErrors == ["选定模型不可用"])
    }

    static func verifyChatModelLaunch(ssh: SSHClient, profile: HostProfile, fixture: URL) async throws {
        try await verifyCodexModel(ssh: ssh, profile: profile, fixture: fixture)
        let magpie = Magpie(ssh: ssh)
        let claudeEfforts = try await magpie.thinkingEfforts(for: .claude, modelID: nil)
        let grokEfforts = try await magpie.thinkingEfforts(for: .grok, modelID: "test/grok")
        precondition(claudeEfforts == [.low, .high] && grokEfforts == [.none, .low])
        let claude = AgentBridge(ssh: ssh, profile: profile, agentKind: .claude)
        try await claude.start(modelID: "test/first") { _ in }
        let sessionID = await claude.activeSessionId
        try await claude.start(modelID: "test/next", effort: .low) { _ in }
        let resumedID = await claude.activeSessionId
        precondition(sessionID != nil && sessionID == resumedID)
        let switched = try launchArguments(.claude, in: fixture)
        precondition(switched.contains("test/next[1m]") && switched.contains("--resume"))
        precondition(switched.contains("--effort") && switched.contains("low"))
        precondition(!switched.contains("--sandbox"), "Claude 不应带上 Codex 沙箱参数")
        try await claude.start(modelID: "test/next", effort: .high) { _ in }
        let effortOnly = try launchArguments(.claude, in: fixture)
        precondition(effortOnly.contains("high") && effortOnly.contains("--resume"))
        try await claude.start { _ in }
        let reset = try launchArguments(.claude, in: fixture)
        precondition(reset.contains("sonnet") && reset.contains("--resume"))
        await claude.stop()

        let grok = AgentBridge(ssh: ssh, profile: profile, agentKind: .grok)
        try await grok.start(workdir: fixture.path, modelID: "test/first") { _ in }
        try await grok.start(workdir: fixture.path, modelID: "test/picked", effort: .high) { _ in }
        let args = try launchArguments(.grok, in: fixture)
        precondition(args.contains("magpie/test/picked") && args.contains("--reasoning-effort") && args.contains("high"))
        precondition(!args.contains("--sandbox"), "Grok 不应带上 Codex 沙箱参数")
        try await grok.start(workdir: fixture.path, modelID: "test/picked") { _ in }
        let updates = try String(contentsOf: fixture.appendingPathComponent("grok.settings"), encoding: .utf8)
        let lastUpdate = try JSONDecoder().decode([String: String].self, from: Data(updates.split(whereSeparator: \.isNewline).last!.utf8))
        precondition(lastUpdate["configId"] == "reasoning_effort" && lastUpdate["value"] == "low")
        await grok.stop()
        print("PASS: 三种 Agent 应用聊天模型和思考强度，Grok 能恢复默认强度")
    }

    static func containsSequence(_ args: [String], _ expected: [String]) -> Bool {
        guard !expected.isEmpty, args.count >= expected.count else { return false }
        for start in 0...(args.count - expected.count) {
            if Array(args[start..<(start + expected.count)]) == expected { return true }
        }
        return false
    }

    /// 三种沙箱都走 `codex exec`，并和 Magpie 的 `-c` / `--model`、推理强度叠在一起。
    static func verifyCodexSandboxModes(ssh: SSHClient, profile: HostProfile, fixture: URL) async throws {
        precondition(
            CodexSandboxPolicy.workspaceWrite.execArguments(quote: ShellQuoting.quote)
                == " --sandbox workspace-write --ask-for-approval never -c 'sandbox_workspace_write.network_access=true'"
        )
        precondition(
            CodexSandboxPolicy.workspaceWrite.execArguments(quote: ShellQuoting.psQuote)
                == " --sandbox workspace-write --ask-for-approval never -c 'sandbox_workspace_write.network_access=true'"
        )
        precondition(
            CodexSandboxPolicy.fullAccess.execArguments(quote: ShellQuoting.psQuote)
                == " --sandbox danger-full-access --ask-for-approval never"
        )
        precondition(
            CodexSandboxPolicy.readOnly.execArguments(quote: ShellQuoting.quote)
                == " --sandbox read-only --ask-for-approval never"
        )
        precondition(!CodexSandboxPolicy.fullAccess.execArguments(quote: ShellQuoting.quote).contains("--yolo"))
        precondition(!CodexSandboxPolicy.fullAccess.execArguments(quote: ShellQuoting.quote).contains("--trust"))
        let note = CodexSandboxPolicy.explanation
        for token in [".git", ".aws", ".codex", ".agents", "完全放开"] {
            precondition(note.contains(token), "沙箱说明缺少 \(token)")
        }

        let modes: [(CodexSandboxPolicy, [String], String)] = [
            (.workspaceWrite, [
                "--sandbox", "workspace-write", "--ask-for-approval", "never", "-c",
                "sandbox_workspace_write.network_access=true",
            ], "workspace"),
            (.fullAccess, [
                "--sandbox", "danger-full-access", "--ask-for-approval", "never",
            ], "full"),
            (.readOnly, [
                "--sandbox", "read-only", "--ask-for-approval", "never",
            ], "read-only"),
        ]
        let codex = AgentBridge(ssh: ssh, profile: profile, agentKind: .codex)
        for (policy, expected, label) in modes {
            try await codex.runOnce(
                prompt: "sandbox-\(label)", modelID: "test/codex", effort: .high, sandbox: policy
            ) { _ in }
            let args = try launchArguments(.codex, in: fixture)
            precondition(args.first == "exec", args.joined(separator: " "))
            precondition(args.contains("--json") && args.contains("--skip-git-repo-check"))
            precondition(containsSequence(args, expected), "\(label) 参数不完整: \(args)")
            precondition(args.contains(#"model_reasoning_effort="high""#), "思考强度应和沙箱一起保留")
            precondition(args.contains(#"model_provider="magpie""#"))
            precondition(args.contains("--model") && args.contains("test/codex"))
            precondition(args.contains { $0.contains("model_providers.magpie=") && $0.contains("http://127.0.0.1:47321/v1") })
            let sandboxAt = args.firstIndex(of: "--sandbox")
            let modelAt = args.firstIndex(of: "--model")
            let effortAt = args.firstIndex(where: { $0.contains("model_reasoning_effort=") })
            precondition(sandboxAt != nil && modelAt != nil && effortAt != nil && sandboxAt! > modelAt! && sandboxAt! > effortAt!,
                         "沙箱参数应接在 Magpie 和思考强度之后")
            for banned in ["--trust", "--yolo", "on-request", "untrusted", "--add-dir"] {
                precondition(!args.contains(banned), "不应出现 \(banned)")
            }
            precondition(args.filter { $0 == "--ask-for-approval" }.count == 1)
            precondition(args.filter { $0 == "never" }.count == 1)
            precondition(args.contains("sandbox-\(label)"))
            if policy != .workspaceWrite {
                precondition(!args.contains("workspace-write"))
                precondition(!args.contains { $0.contains("network_access") })
            }
            if policy != .fullAccess {
                precondition(!args.contains("danger-full-access"))
                precondition(!args.contains("--yolo"))
            }
            if policy != .readOnly {
                precondition(!args.contains("read-only"))
            }
        }

        // 不传档位时仍是默认的项目内可写，并且没有模型时不带 Magpie 的 -c。
        let bare = AgentBridge(ssh: ssh, profile: profile, agentKind: .codex)
        let pidsURL = fixture.appendingPathComponent("codex.pids")
        try? FileManager.default.removeItem(at: pidsURL)
        let task = Task { try await bare.runOnce(prompt: "bare-sandbox") { _ in } }
        var bareArgs: [String] = []
        for _ in 0..<150 {
            if let args = try? launchArguments(.codex, in: fixture),
               args.contains("bare-sandbox"),
               FileManager.default.fileExists(atPath: pidsURL.path) {
                bareArgs = args
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        _ = await bare.stop()
        _ = try? await task.value
        try await Task.sleep(for: .milliseconds(180))
        precondition(bareArgs.contains("bare-sandbox"), "未写上默认沙箱的启动参数")
        precondition(containsSequence(bareArgs, modes[0].1))
        precondition(!bareArgs.contains("--model"))
        precondition(!bareArgs.contains { $0.contains("model_provider=") })
        try assertNoProcesses(kind: .codex, fixture: fixture)
        print("PASS: Codex 三种沙箱与 Magpie -c 同时生效")
    }

    @MainActor
    static func verifyCodexSandboxPersistence() throws {
        let store = isolatedStore()
        // 不用验收夹具的目录：打开对话会在后台连一次 SSH，不能去碰还在用的 fixture。
        let host = HostProfile(
            name: "sandbox", host: "unused", user: "test",
            remotePath: "/tmp/kingagent-sandbox-\(UUID().uuidString)"
        )
        store.upsert(host)
        let project = store.upsertProject(ProjectItem(hostID: host.id, name: "sandbox", remotePath: host.remotePath))
        let created = store.createConversation(hostID: profile.id, projectID: project.id, agentKind: .codex, title: "Codex")
        let other = store.createConversation(hostID: profile.id, projectID: project.id, agentKind: .codex, title: "另一个")
        let claude = store.createConversation(hostID: profile.id, projectID: project.id, agentKind: .claude, title: "Claude")
        precondition(created.codexSandbox == .workspaceWrite, "新 Codex 对话默认项目内可写")
        precondition(other.codexSandbox == .workspaceWrite)
        precondition(claude.codexSandbox == nil, "非 Codex 对话不写沙箱档位")

        let old = """
        {"id":"55555555-5555-4555-8555-555555555555","hostID":"\(host.id.uuidString)","projectID":"\(project.id.uuidString)","title":"旧 Codex","agentKind":"codex","createdAt":750000000,"updatedAt":750000000,"messages":[]}
        """
        let legacy = try JSONDecoder().decode(ConversationItem.self, from: Data(old.utf8))
        precondition(legacy.codexSandbox == nil, "旧 tree.json 缺字段时必须解成 nil")
        precondition(legacy.agentKind == .codex)

        store.conversations.append(legacy)
        let controller = SessionController()
        controller.selectConversation(id: created.id, store: store)
        precondition(controller.chatAgentKind == .codex)
        precondition(controller.chatCodexSandbox == .workspaceWrite, "未改过的对话显示默认档")
        controller.selectCodexSandbox(.readOnly, for: other.id)
        precondition(store.conversation(id: other.id)?.codexSandbox == .workspaceWrite, "不能改到没选中的对话")
        controller.selectCodexSandbox(.fullAccess, for: created.id)
        precondition(controller.chatCodexSandbox == .fullAccess)
        controller.selectChatModel("test/codex", for: created.id)
        precondition(controller.chatModelID == "test/codex")
        precondition(controller.chatThinkingEffort == nil, "换模型仍应清掉思考强度")
        precondition(controller.chatCodexSandbox == .fullAccess, "换模型不应清掉沙箱")
        let saved = try ConversationExport.jsonData(store.conversation(id: created.id)!)
        let roundTrip = try JSONDecoder().decode(ConversationItem.self, from: saved)
        precondition(roundTrip.codexSandbox == .fullAccess)
        precondition(ConversationExport.markdown(roundTrip).contains("沙箱：完全放开"))

        controller.selectConversation(id: other.id, store: store)
        precondition(controller.chatCodexSandbox == .workspaceWrite, "对话之间不能串用沙箱")
        controller.selectCodexSandbox(.readOnly, for: other.id)
        controller.selectConversation(id: created.id, store: store)
        precondition(controller.chatCodexSandbox == .fullAccess, "切回应恢复这则对话自己的沙箱")
        precondition(store.conversation(id: other.id)?.codexSandbox == .readOnly)
        controller.selectConversation(id: legacy.id, store: store)
        precondition(controller.chatAgentKind == .codex, "旧记录应能作为 Codex 对话打开")
        precondition(store.conversation(id: legacy.id)?.codexSandbox == nil)
        precondition(controller.chatCodexSandbox == .workspaceWrite, "旧对话没写档位时界面按默认档显示")
        print("PASS: Codex 沙箱按对话保存，旧记录仍可解码")
    }

    /// `codex exec --json` 的线程事件。工具调用必须变成工具卡，协议行不能刷进聊天。
    @MainActor
    static func verifyCodexEventParsing() {
        func events(_ line: String) -> [RemoteAgentEvent] {
            AgentBridge.parseAgentEvents(line, kind: .codex).events
        }
        func silent(_ line: String) {
            let parsed = AgentBridge.parseAgentEvents(line, kind: .codex)
            precondition(parsed.events.isEmpty && parsed.isProtocol, line)
        }

        silent(#"{"type":"thread.started","thread_id":"thread_1"}"#)
        silent(#"{"type":"turn.started"}"#)
        silent(#"{"type":"item.started","item":{"id":"item_9","type":"agent_message","text":"不要重复"}}"#)
        silent(#"{"type":"item.updated","item":{"id":"item_1","type":"command_execution","command":"git status","status":"in_progress"}}"#)

        let started = events(#"{"type":"item.started","item":{"id":"item_1","type":"command_execution","command":"git status","aggregated_output":"","status":"in_progress"}}"#)
        precondition(started.count == 1)
        if case .toolStart(let id, let name, let input) = started[0] {
            precondition(id == "item_1" && name == "shell" && input.contains("git status"))
        } else {
            preconditionFailure("command_execution 开始时应打开工具卡")
        }

        let finished = events(#"{"type":"item.completed","item":{"id":"item_1","type":"command_execution","command":"git status","aggregated_output":"clean\n","exit_code":0,"status":"completed"}}"#)
        precondition(finished.count == 2)
        if case .toolEnd(let id, let name, _, let output, let isError, _) = finished[1] {
            precondition(id == "item_1" && name == "shell" && output == "clean\n" && !isError)
        } else {
            preconditionFailure("command_execution 完成时应写回输出")
        }

        let failed = events(#"{"type":"item.completed","item":{"id":"item_2","type":"command_execution","command":"false","aggregated_output":"","exit_code":1,"status":"failed"}}"#)
        if let end = failed.last, case .toolEnd(_, _, _, _, let isError, _) = end {
            precondition(isError)
        } else {
            preconditionFailure("失败的命令应标成错误")
        }

        let message = events(#"{"type":"item.completed","item":{"id":"item_3","type":"agent_message","text":"仓库是干净的。"}}"#)
        if case .assistantText(let text) = message.first {
            precondition(text == "仓库是干净的。")
        } else {
            preconditionFailure("agent_message 应成为助手正文")
        }

        let legacy = events(#"{"type":"item.completed","item":{"id":"item_4","item_type":"assistant_message","text":"旧格式"}}"#)
        if case .assistantText(let text) = legacy.first {
            precondition(text == "旧格式")
        } else {
            preconditionFailure("旧的 assistant_message / item_type 仍应识别")
        }

        let thinking = events(#"{"type":"item.completed","item":{"id":"item_5","type":"reasoning","text":"先看状态"}}"#)
        if case .thinking(let text) = thinking.first {
            precondition(text == "先看状态")
        } else {
            preconditionFailure("reasoning 应成为思考")
        }

        let patch = events(#"{"type":"item.completed","item":{"id":"item_6","type":"file_change","changes":[{"path":"src/App.swift","kind":"update"}],"status":"completed"}}"#)
        if case .toolStart(_, let name, let input) = patch.first {
            precondition(name == "apply_patch" && input.contains("src/App.swift"))
        } else {
            preconditionFailure("file_change 应成为编辑工具")
        }

        let mcp = events(#"{"type":"item.completed","item":{"id":"item_7","type":"mcp_tool_call","server":"docs","tool":"search","arguments":{"q":"codex"},"result":{"content":[{"type":"text","text":"Found 3"}],"structured_content":null},"status":"completed"}}"#)
        if case .toolStart(_, let name, let input) = mcp.first {
            precondition(name == "docs/search" && input.contains("codex"))
        } else {
            preconditionFailure("mcp_tool_call 应保留服务器和工具名")
        }
        if let end = mcp.last, case .toolEnd(_, _, _, let output, let isError, _) = end {
            precondition(output == "Found 3" && !isError)
        } else {
            preconditionFailure("mcp_tool_call 应带回文本结果")
        }

        let todos = events(#"{"type":"item.updated","item":{"id":"item_8","type":"todo_list","items":[{"text":"查看 git 状态","completed":false},{"text":"看依赖","completed":true}]}}"#)
        if case .todoList(let items) = todos.first {
            precondition(items.count == 2 && items[0].content == "查看 git 状态" && items[0].status == .pending)
            precondition(items[1].status == .completed)
        } else {
            preconditionFailure("todo_list 应进入任务清单")
        }

        let done = AgentBridge.parseAgentEvents(#"{"type":"turn.completed","usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":2}}"#, kind: .codex)
        if case .done = done.events.first {
            precondition(done.isProtocol)
        } else {
            preconditionFailure("turn.completed 应结束回合")
        }

        let failedTurn = events(#"{"type":"turn.failed","error":{"message":"stream disconnected"}}"#)
        if case .error(let message) = failedTurn.first {
            precondition(message == "stream disconnected")
        } else {
            preconditionFailure("turn.failed 应成为错误")
        }

        let plain = AgentBridge.parseAgentEvents("仓库是干净的。", kind: .codex)
        precondition(plain.events.isEmpty && !plain.isProtocol, "非 JSON 行留给文本兜底，不能当成协议丢掉")

        print("PASS: Codex JSONL 把命令、补丁、MCP 和正文解析成工具与回复")
    }

    @MainActor
    static func verifyClaudeAskResponse(ssh: SSHClient, profile: HostProfile, fixture: URL) async throws {
        let controller = SessionController()
        let store = isolatedStore()
        let conversation = ConversationItem(hostID: profile.id, projectID: UUID(), title: "Ask", agentKind: .claude)
        store.conversations = [conversation]
        controller.selectConversation(id: conversation.id, store: store)
        controller.remotePath = fixture.path
        controller.ssh = ssh
        controller.bridge = AgentBridge(ssh: ssh, profile: profile, agentKind: .claude)
        await controller.sendPrompt("test-ask-response")
        for _ in 0..<100 {
            if !controller.pendingAsks.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(controller.pendingAsks.first?.current?.question == "继续吗？")
        controller.answerAsk("暂不")
        for _ in 0..<100 {
            if controller.chatMessages.contains(where: { $0.text == "已继续处理" }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let resumed = controller.chatMessages.contains { $0.text == "已继续处理" }
        let toolFinished = controller.chatMessages.flatMap(\.toolCalls).contains {
            $0.name == "AskUserQuestion" && $0.output == "已收到答案" && !$0.isRunning
        }
        let leakedResponse = controller.chatMessages.contains { $0.role == .system && $0.text.contains("control_response") }
        let stillRunning = controller.isAgentBusy
        await controller.stopAgent()
        try assertNoProcesses(kind: .claude, fixture: fixture)
        precondition(resumed && toolFinished, "Claude 应继续回答并保留提问工具结果")
        precondition(!leakedResponse, "提问回执不应显示为系统消息")
        precondition(stillRunning, "提问回执不应结束回合")
        print("PASS: Claude 提问保留工具结果，回执不进入聊天，Agent 继续运行")
    }

    @MainActor
    static func verifyClaudeHookWarning(ssh: SSHClient, profile: HostProfile, fixture: URL) async throws {
        let controller = SessionController()
        let store = isolatedStore()
        let conversation = ConversationItem(hostID: profile.id, projectID: UUID(), title: "Hook", agentKind: .claude)
        store.conversations = [conversation]
        controller.selectConversation(id: conversation.id, store: store)
        controller.remotePath = fixture.path
        controller.ssh = ssh
        let bridge = AgentBridge(ssh: ssh, profile: profile, agentKind: .claude)
        controller.bridge = bridge
        await controller.sendPrompt("test-hook-warning")
        let warningPrefixes = ["SessionEnd hook [", "Stop hook ["]
        for _ in 0..<100 {
            if warningPrefixes.allSatisfy({ prefix in
                controller.chatMessages.contains { $0.text.hasPrefix(prefix) }
            }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let hasNotices = warningPrefixes.allSatisfy { prefix in
            controller.chatMessages.contains { $0.text.hasPrefix(prefix) && $0.isNotice == true && !$0.isError }
        }
        let stillRunning = controller.isAgentBusy
            && controller.chatMessages.contains { $0.turnStartedAt != nil && $0.turnFinishedAt == nil }
        let toolRunning = controller.chatMessages.contains { $0.toolCalls.contains(where: \.isRunning) }
        let processAlive = await bridge.processAlive
        await controller.stopAgent()
        try assertNoProcesses(kind: .claude, fixture: fixture)
        precondition(hasNotices && processAlive && stillRunning && toolRunning, "Claude hook 提示不能结束正在运行的回合")
        precondition(!controller.isAgentBusy && controller.chatMessages.contains { $0.turnFinishedAt != nil })
        precondition(!controller.chatMessages.contains { $0.toolCalls.contains(where: \.isRunning) })
        print("PASS: Claude hook 失败时保持回合运行，停止操作仍可终止进程")
    }

    /// 自定义模型的诊断行，以及把它包进 `result` 错误，都不能把还在跑的回合收掉。
    @MainActor
    static func verifyClaudeUnrecognizedModel(ssh: SSHClient, profile: HostProfile, fixture: URL) async throws {
        let controller = SessionController()
        let store = isolatedStore()
        let conversation = ConversationItem(hostID: profile.id, projectID: UUID(), title: "Model", agentKind: .claude)
        store.conversations = [conversation]
        controller.selectConversation(id: conversation.id, store: store)
        controller.remotePath = fixture.path
        controller.ssh = ssh
        let bridge = AgentBridge(ssh: ssh, profile: profile, agentKind: .claude)
        controller.bridge = bridge
        await controller.sendPrompt("test-unrecognized-model")
        let notice = "[claude-code:unrecognized_model]"
        for _ in 0..<100 {
            let sawNotice = controller.chatMessages.contains { $0.text.contains(notice) }
            let sawTool = controller.chatMessages.contains { $0.toolCalls.contains { $0.name == "Bash" && $0.isRunning } }
            if sawNotice && sawTool { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let noticeMessage = controller.chatMessages.first { $0.text.contains(notice) }
        let stillRunning = controller.isAgentBusy && controller.canStopAgent
            && controller.chatMessages.contains { $0.turnStartedAt != nil && $0.turnFinishedAt == nil }
        let toolRunning = controller.chatMessages.contains { $0.toolCalls.contains { $0.name == "Bash" && $0.isRunning } }
        let thinking = controller.liveThinking.contains("用户想查看当前项目的状态")
        let processAlive = await bridge.processAlive
        await controller.stopAgent()
        try assertNoProcesses(kind: .claude, fixture: fixture)
        precondition(noticeMessage?.isNotice == true && noticeMessage?.isError != true, "未识别模型应显示为提示，不是失败")
        precondition(processAlive && stillRunning && toolRunning && thinking, "未识别模型的诊断不能结束仍在运行的回合")
        precondition(!controller.isAgentBusy && !controller.canStopAgent)
        precondition(controller.chatMessages.contains { $0.turnFinishedAt != nil })
        precondition(!controller.chatMessages.contains { $0.toolCalls.contains(where: \.isRunning) })
        print("PASS: Claude 未识别模型的诊断保持回合运行，停止仍可终止进程")
    }

    /// `result` 先到、工具随后才到时，界面要重新打开这一轮，否则停止按钮会消失。
    @MainActor
    static func verifyPrematureDoneReopens(ssh: SSHClient, profile: HostProfile, fixture: URL) async throws {
        let controller = SessionController()
        let store = isolatedStore()
        let conversation = ConversationItem(hostID: profile.id, projectID: UUID(), title: "Done", agentKind: .claude)
        store.conversations = [conversation]
        controller.selectConversation(id: conversation.id, store: store)
        controller.remotePath = fixture.path
        controller.ssh = ssh
        let bridge = AgentBridge(ssh: ssh, profile: profile, agentKind: .claude)
        controller.bridge = bridge
        await controller.sendPrompt("test-premature-done")
        for _ in 0..<100 {
            if controller.chatMessages.contains(where: { $0.toolCalls.contains { $0.name == "Bash" && $0.isRunning } }) {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let reopened = controller.isAgentBusy && controller.canStopAgent
            && controller.chatMessages.contains { $0.turnStartedAt != nil && $0.turnFinishedAt == nil }
        let toolRunning = controller.chatMessages.contains { $0.toolCalls.contains { $0.name == "Bash" && $0.isRunning } }
        await controller.stopAgent()
        try assertNoProcesses(kind: .claude, fixture: fixture)
        precondition(reopened && toolRunning, "过早的 result 之后还有工具时，回合应重新打开")
        precondition(!controller.isAgentBusy && controller.chatMessages.contains { $0.turnFinishedAt != nil })
        precondition(!controller.chatMessages.contains { $0.toolCalls.contains(where: \.isRunning) })
        print("PASS: 过早的 result 不会把仍在调用工具的回合留在无法停止的状态")
    }

    @MainActor
    static func verifyClaudeNoticeParsing() {
        let notice = "[claude-code:unrecognized_model] {\"model\":\"thinking-api/deepseek-v4.1-flash[1m]\",\"query_source\":\"sdk\"}"
        let wrappedObject: [String: Any] = ["type": "result", "subtype": "error", "error": notice]
        let wrappedData = try! JSONSerialization.data(withJSONObject: wrappedObject)
        let wrapped = AgentBridge.parseAgentEvents(String(decoding: wrappedData, as: UTF8.self), kind: .claude)
        precondition(wrapped.events.count == 1)
        if case .system(let text) = wrapped.events[0] {
            precondition(text == notice)
        } else {
            preconditionFailure("包在 result 里的未识别模型诊断应是系统提示，不是回合失败")
        }
        let real = AgentBridge.parseAgentEvents(
            #"{"type":"result","subtype":"error","error":"API Error: invalid model"}"#,
            kind: .claude
        )
        if case .error = real.events.first {
        } else {
            preconditionFailure("真正的 result 错误仍应结束回合")
        }
        let done = AgentBridge.parseAgentEvents(
            #"{"type":"result","subtype":"success","result":"ok"}"#,
            kind: .claude
        )
        if case .done = done.events.first {
        } else {
            preconditionFailure("成功的 result 仍应结束回合")
        }
        precondition(AgentNotice.looksLikeNotice(notice))
        precondition(AgentNotice.looksLikeNotice("Error: \(notice)"))
        precondition(!AgentNotice.looksLikeNotice("我在正文里提到 [claude-code:unrecognized_model] 只是引用"))
        print("PASS: result 中的未识别模型诊断不会被解析成回合失败")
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
        // 写入进了管道之后，夹具进程才把这一行记到文件里。send 返回只说明字节进了管道。
        var prompts = (try? String(contentsOf: promptsURL, encoding: .utf8)) ?? ""
        for _ in 0..<50 where prompts.count <= previous.count {
            try await Task.sleep(for: .milliseconds(20))
            prompts = (try? String(contentsOf: promptsURL, encoding: .utf8)) ?? ""
        }
        let stopped = await bridge.stop()
        precondition(stopped)
        precondition(prompts.count > previous.count,
                     "切换对话不能丢掉已经提交的消息 prev=\(previous.count) now=\(prompts.count)")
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
        try await bridge.start(resumeSessionID: sessionID) { _ in }
        let launch = try JSONDecoder().decode([String].self, from: Data(contentsOf: fixture.appendingPathComponent("claude.launch")))
        let modelFlag = launch.indices.dropLast().first { launch[$0] == "--model" }
        precondition(modelFlag.map { launch[$0 + 1] } == "sonnet", "恢复 Claude 时应使用 Magpie 写入的模型别名")
        controller.bridge = bridge
        await controller.startPersistentClaude()
        try "high".write(to: fixture.appendingPathComponent("claude.magpie-effort"), atomically: true, encoding: .utf8)
        await ssh.setFailNextStop()
        await controller.sendPrompt("Magpie 推理强度已更改")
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
        let catalog = SlashCommands.resolved(remoteNames: ["remote-only", "model", "effort", "fast"])
        precondition(catalog.map(\.name) == ["model", "effort", "remote-only"], "聊天设置命令应使用聊天区选择器")
        controller.composerText = "/model test"
        await controller.sendPrompt(controller.composerText)
        precondition(controller.composerText.isEmpty && controller.chatMessages.last?.text.contains("输入框") == true)
        _ = await bridge.stop()
        controller.selectChatModel("test/first", for: first.id)
        controller.selectThinkingEffort(.high, for: first.id)
        controller.selectChatModel("test/stale", for: second.id)
        precondition(controller.chatModelID == "test/first" && controller.chatThinkingEffort == .high)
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
        precondition(controller.chatModelID == nil && controller.chatThinkingEffort == nil, "对话之间不能串用模型和思考强度")
        controller.remoteSlashCommandNames = ["only-b"]
        try FileManager.default.removeItem(at: gate)
        await starting.value
        precondition(controller.remoteSlashCommandNames == ["only-b"], "后台 init 不能覆盖前台命令")

        store.hosts = [profile]
        store.projects = [project]
        controller.selectConversation(id: first.id, store: store)
        precondition(controller.remoteSlashCommandNames == ["remote-only"], "切回后必须恢复后台更新的命令")
        precondition(controller.chatModelID == "test/first", "切回时应恢复对话选择的模型")
        precondition(controller.chatThinkingEffort == .high, "切回时应恢复对话选择的思考强度")
        controller.selectChatModel("test/other", for: first.id)
        precondition(controller.chatThinkingEffort == nil, "换模型时应恢复默认强度")
        controller.selectConversation(id: second.id, store: store)
        precondition(controller.remoteSlashCommandNames == ["only-b"], "不同对话的命令必须独立保存")
        controller.selectConversation(id: fresh.id, store: store)
        precondition(controller.remoteSlashCommandNames.isEmpty, "新对话不能继承其他对话的命令")
        _ = await bridge.stop()
        print("PASS: 远端命令按对话恢复，后台 init 正确归属且新对话不串用")
    }

    @MainActor
    static func verifyQuitStopsAgents(profile: HostProfile, fixture: URL) async throws {
        let empty = StaleRunCleanup.notice(from: #"{"stopped":[],"failed":[]}"#)
        let stopped = StaleRunCleanup.notice(from: "noise\n" + #"{"stopped":["abc"],"failed":[]}"#)
        let failed = StaleRunCleanup.notice(from: #"{"stopped":["abc"],"failed":["bad"]}"#)
        precondition(empty == nil, "没有遗留进程时不应提示")
        precondition(
            stopped?.isError == false && stopped?.text.contains("1") == true,
            stopped?.text ?? "没有解析出停止结果"
        )
        precondition(failed?.isError == true && failed?.text.contains("失败") == true, failed?.text ?? "没有解析出失败结果")
        precondition(StaleRunCleanup.failureNotice("SSH 命令超时").text.contains("遗留"))

        let ssh = SSHClient(fixture: fixture)
        let store = isolatedStore()
        let sessionID = UUID().uuidString
        var conversation = ConversationItem(hostID: profile.id, projectID: UUID(), title: "退出", agentKind: .claude)
        conversation.claudeSessionID = sessionID
        store.conversations = [conversation]
        let controller = SessionController()
        controller.selectConversation(id: conversation.id, store: store)
        controller.remotePath = fixture.path
        controller.ssh = ssh
        let bridge = AgentBridge(ssh: ssh, profile: profile, agentKind: .claude)
        controller.bridge = bridge
        await controller.startPersistentClaude()
        let alive = await bridge.processAlive
        precondition(alive && controller.hasRunningAgents, "退出前应有正在运行的 Agent")
        await controller.shutdownForTermination()
        try assertNoProcesses(kind: .claude, fixture: fixture)
        let disconnects = await ssh.disconnectCount
        precondition(disconnects == 1, "退出应关掉 SSH ControlMaster")
        precondition(store.conversation(id: conversation.id)?.claudeSessionID == sessionID, "停止进程不能丢掉可恢复的会话")
        precondition(!controller.hasRunningAgents)
        print("PASS: 退出时停止远端 Agent、写盘并关闭连接")

        await ssh.setStaleReapMode(.fail("SSH 命令超时"))
        let warned = SessionController()
        warned.selectConversation(id: conversation.id, store: store)
        await warned.reapStaleRemoteRuns(client: ssh, conversationID: conversation.id)
        let warning = warned.chatMessages.last
        precondition(warning?.isError == true && warning?.text.contains("失败") == true && warning?.text.contains("遗留") == true)
        print("PASS: 清理遗留运行失败时提示，不阻断恢复")

        let hanging = SSHClient(fixture: fixture)
        await hanging.setHangStop(true)
        let slow = SessionController()
        slow.selectConversation(id: conversation.id, store: store)
        slow.remotePath = fixture.path
        slow.ssh = hanging
        let hungBridge = AgentBridge(ssh: hanging, profile: profile, agentKind: .claude)
        slow.bridge = hungBridge
        await slow.startPersistentClaude()
        let started = ContinuousClock.now
        await slow.shutdownForTermination(timeout: .milliseconds(400))
        let elapsed = ContinuousClock.now - started
        if let data = try? Data(contentsOf: fixture.appendingPathComponent("claude.pids")),
           let pids = try? JSONDecoder().decode([Int32].self, from: data) {
            for pid in pids where kill(pid, 0) == 0 {
                kill(pid, SIGKILL)
            }
        }
        precondition(elapsed < .seconds(2), "SSH 无响应时退出不能一直等")
        print("PASS: SSH 无响应时退出在时限内返回")
    }

    @MainActor
    static func verifyStaleRunsBeforeResume(profile: HostProfile, fixture: URL) async throws {
        let ssh = SSHClient(fixture: fixture)
        await ssh.setStaleReapMode(.perform)
        let sessionID = UUID().uuidString
        let store = isolatedStore()
        var conversation = ConversationItem(hostID: profile.id, projectID: UUID(), title: "遗留", agentKind: .claude)
        conversation.claudeSessionID = sessionID
        store.conversations = [conversation]
        let bridge = AgentBridge(ssh: ssh, profile: profile, agentKind: .claude)
        try await bridge.start(resumeSessionID: sessionID) { _ in }
        let stalePIDs = try JSONDecoder().decode([Int32].self, from: Data(contentsOf: fixture.appendingPathComponent("claude.pids")))
        precondition(!stalePIDs.isEmpty)

        let controller = SessionController()
        controller.selectConversation(id: conversation.id, store: store)
        controller.remotePath = fixture.path
        controller.ssh = ssh
        controller.bridge = bridge
        await controller.reapStaleRemoteRuns(client: ssh, conversationID: conversation.id)
        try assertNoProcesses(kind: .claude, fixture: fixture)
        let notice = controller.chatMessages.last
        precondition(notice?.isError == false && notice?.text.contains("遗留") == true, "应说明已清掉上次留下的 Agent")
        await bridge.stop()

        let resumed = AgentBridge(ssh: ssh, profile: profile, agentKind: .claude)
        try await resumed.start(resumeSessionID: sessionID) { _ in }
        let resumedAlive = await resumed.processAlive
        precondition(resumedAlive, "清掉遗留进程后应能重新恢复会话")
        await resumed.stop()
        try assertNoProcesses(kind: .claude, fixture: fixture)
        await ssh.cleanup()
        print("PASS: 恢复会话前按运行目录清掉上次留下的 Agent")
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
            await ssh.setFailNextStop()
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
