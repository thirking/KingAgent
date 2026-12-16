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

private final class HarnessPipeDrain: @unchecked Sendable {
    private let pipe: Pipe
    init(_ pipe: Pipe) { self.pipe = pipe }
    func readToEnd() -> Data { pipe.fileHandleForReading.readDataToEndOfFile() }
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
        precondition(command.range(of: #"\bmagpie(?:\s|\)|\.exe)"#, options: .regularExpression) == nil)
        precondition(!command.contains("/v1/chat/completions") && !command.contains("model_providers.magpie"))
        if launchDelay != .zero { try await Task.sleep(for: launchDelay) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: powershellInterpreter ?? "/bin/bash")
        process.arguments = powershellInterpreter == nil ? ["-c", command] : ["-NoLogo", "-NoProfile", "-Command", command]
        process.environment = ProcessInfo.processInfo.environment.merging([
            "PATH": fixture.path + ":" + (ProcessInfo.processInfo.environment["PATH"] ?? ""),
            "TMPDIR": fixture.path,
            "CLAUDE_CONFIG_DIR": fixture.appendingPathComponent("claude config").path,
            "ANTHROPIC_BASE_URL": "https://gateway.example.test",
            "ANTHROPIC_AUTH_TOKEN": "original-auth",
            "ANTHROPIC_API_KEY": "original-key",
            "CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY": "1",
            "CLAUDE_CODE_MODEL_CAPABILITIES": "fixture-capabilities",
        ]) { _, new in new }
        processes.append(process)
        return process
    }

    @discardableResult
    func run(_ command: String, cwd: String? = nil, timeout: TimeInterval? = 60, input: Data? = nil) async throws -> String {
        try Task.checkCancellation()
        if failNextStop, command.contains("'stop'") {
            failNextStop = false
            throw SSHError.processFailed("模拟停止命令失败")
        }
        if hangStop, command.contains("'stop'") {
            try await Task.sleep(for: .seconds(3))
            throw SSHError.timeout
        }
        let process = try await makeExecProcess(command, cwd: cwd)
        let outPipe = Pipe()
        let errPipe = Pipe()
        let stdin = input.map { _ in Pipe() }
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = stdin ?? FileHandle.nullDevice
        try process.run()
        if let input, let writer = stdin?.fileHandleForWriting {
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            try? writer.write(contentsOf: input)
            try? writer.close()
        }
        let outDrain = HarnessPipeDrain(outPipe)
        let errDrain = HarnessPipeDrain(errPipe)
        async let outData = Task.detached { outDrain.readToEnd() }.value
        async let errData = Task.detached { errDrain.readToEnd() }.value
        let (stdoutBytes, stderrBytes) = await (outData, errData)
        process.waitUntilExit()
        let stdout = String(decoding: stdoutBytes, as: UTF8.self)
        let stderr = String(decoding: stderrBytes, as: UTF8.self)
        if process.terminationStatus != 0 {
            throw SSHError.commandFailed(exit: process.terminationStatus, stderr: stderr.isEmpty ? stdout : stderr)
        }
        return stdout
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
    var approvals: [PendingToolApproval] = []
    var resolved: [UUID] = []
    var asks: [PendingAsk] = []
    var done = false

    func record(_ event: RemoteAgentEvent) {
        if case .assistantText(let text) = event { texts.append(text) }
        if case .error(let message) = event { errors.append(message) }
        if case .approval(let approval) = event { approvals.append(approval) }
        if case .approvalResolved(let id) = event { resolved.append(id) }
        if case .ask(let question) = event { asks.append(question) }
        if case .done = event { done = true }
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
        if kind == 'codex' and sys.argv[1:] == ['debug', 'models']:
            model = {'slug': 'test/codex', 'display_name': 'Fixture Codex', 'visibility': 'list',
                     'supported_reasoning_levels': [{'effort': e} for e in ('none', 'low', 'high', 'ultra')]}
            print(json.dumps({'models': [model, dict(model), dict(model, slug='hidden', visibility='hide')]}))
            sys.exit(0)
        if kind == 'grok' and sys.argv[1:] == ['--no-auto-update', 'models']:
            print('Default model: test/default\\n\\nAvailable models:\\n  * test/default (default)\\n  - test/picked\\n  - test/picked\\n  - configured/prefix@grok')
            sys.exit(0)
        if kind == 'claude':
            assert os.environ['ANTHROPIC_BASE_URL'] == 'https://gateway.example.test'
            assert os.environ['ANTHROPIC_AUTH_TOKEN'] == 'original-auth'
            assert os.environ['ANTHROPIC_API_KEY'] == 'original-key'
            assert os.environ['CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY'] == '1'
            assert os.environ['CLAUDE_CODE_MODEL_CAPABILITIES'] == 'fixture-capabilities'
        if kind == 'claude' and '--input-format' in sys.argv and '--include-partial-messages' not in sys.argv:
            with open(\(String(reflecting: fixture.path)) + '/claude.init-calls.jsonl', 'a') as log:
                log.write(json.dumps(sys.argv[1:]) + '\\n')
            mode_file = \(String(reflecting: fixture.path)) + '/claude-init-mode'
            mode = open(mode_file).read().strip() if os.path.exists(mode_file) else 'fail'
            if mode == 'not-found':
                print('bash: claude: command not found', file=sys.stderr, flush=True)
                sys.exit(127)
            if mode == 'fail':
                print('claude initialize failed', file=sys.stderr, flush=True)
                sys.exit(1)
            if mode == 'legacy-flags' and ('--strict-mcp-config' in sys.argv or '--no-session-persistence' in sys.argv):
                print("error: unknown option '--strict-mcp-config'", file=sys.stderr, flush=True)
                sys.exit(1)
            req = json.loads(sys.stdin.readline())
            assert req['type'] == 'control_request' and req['request_id'] == '1' and req['request']['subtype'] == 'initialize', req
            if mode == 'empty':
                print(json.dumps({'type': 'system', 'subtype': 'hook_started', 'hook_id': 'h1'}), flush=True)
                sys.exit(0)
            print('non-json warmup log', flush=True)
            print(json.dumps({'type': 'system', 'subtype': 'hook_started', 'hook_id': 'h1'}), flush=True)
            print(json.dumps({'type': 'system', 'subtype': 'hook_response', 'hook_id': 'h1', 'outcome': 'success'}), flush=True)
            if mode == 'legacy-flags':
                models = [
                    {'value': 'default', 'resolvedModel': 'legacy/base', 'displayName': 'Default'},
                    {'value': 'legacy/pro[1m]', 'resolvedModel': 'legacy/pro', 'displayName': 'Legacy Pro'},
                ]
            else:
                models = [
                    {'value': 'default', 'resolvedModel': 'thirking-api/deepseek-v4.1-flash[1m]', 'displayName': 'Default (recommended)'},
                    {'value': '-invalid-flag', 'displayName': 'Bad Flag'},
                    {'value': 'bad space', 'displayName': 'Bad Space'},
                    {'value': 'auto/claude-opus-5[1m]', 'resolvedModel': 'auto/claude-opus-5', 'displayName': 'Claude Opus 5', 'supportsEffort': True, 'supportedEffortLevels': ['low', 'medium', 'high']},
                    {'value': 'auto/gpt-5.6-luna', 'resolvedModel': 'auto/gpt-5.6-luna', 'displayName': 'GPT-5.6 Luna', 'supportsEffort': False},
                    {'value': 'thirking-api/deepseek-v4.1-flash[1m]', 'resolvedModel': 'thirking-api/deepseek-v4.1-flash[1m]', 'displayName': 'DeepSeek V4.1 Flash'},
                    {'value': 'opus', 'resolvedModel': 'thirking-api/deepseek-v4.1-flash[1m]', 'displayName': 'Opus'},
                ]
            print(json.dumps({'type': 'control_response', 'response': {'subtype': 'success', 'request_id': '1', 'response': {'models': models}}}), flush=True)
            sys.exit(0)
        with open(\(String(reflecting: fixture.path)) + '/' + kind + '.launch', 'w') as launch:
            json.dump(sys.argv[1:], launch)
        if kind == 'codex':
            assert sys.argv[1:4] == ['app-server', '--listen', 'stdio://'], sys.argv
            def receive(method):
                frame = json.loads(sys.stdin.readline())
                assert frame['method'] == method, frame
                return frame
            def reply(request, **result):
                print(json.dumps({'id': request['id'], 'result': result}), flush=True)
            def notify(method, **params):
                print(json.dumps({'method': method, 'params': params}), flush=True)
            reply(receive('initialize'), userAgent='fixture')
            receive('initialized')
            thread = receive('thread/start')
            reply(thread, thread={'id': 'fixture-thread'})
            turn = receive('turn/start')
            reply(turn, turn={'id': 'fixture-turn'})
            if turn['params']['input'][0]['text'] == 'fixture':
                model = thread['params']['model']
                assert model in ('test/codex', 'test/unavailable'), model
                result = {'id': 'fixture-turn', 'status': 'completed'}
                if model == 'test/unavailable':
                    result.update(status='failed', error={'message': '选定模型不可用'})
                notify('turn/completed', threadId='fixture-thread', turn=result)
                assert not sys.stdin.read()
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
                if kind == 'codex':
                    notify('item/completed', item={'type': 'agentMessage', 'text': 'still running'})
                else:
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
                    result['_meta'] = {'modelState': {
                        'currentModelId': 'test/default',
                        'availableModels': [
                            {'modelId': 'test/default', '_meta': {'reasoningEffort': 'low'}},
                            {'modelId': 'test/picked', '_meta': {'reasoningEffort': 'low'}}
                        ]
                    }}
                if method == 'session/resume':
                    result = {'models': {'currentModelId': 'test/first'}}
                if method in ('session/resume', 'session/set_config_option'):
                    result['configOptions'] = [
                        {'id': 'reasoning_effort', 'currentValue': 'medium', 'options': [{'value': 'low'}, {'value': 'high'}]},
                    ]
                if method in ('session/set_config_option', 'session/set_model'):
                    with open(\(String(reflecting: fixture.path)) + '/grok.settings', 'a') as settings:
                        settings.write(json.dumps(params) + '\\n')
                if method == 'session/set_config_option' and params['configId'] == 'model' and params['value'] == 'test/picked':
                    print(json.dumps({'jsonrpc': '2.0', 'id': msg['id'], 'error': {'code': -32601, 'message': 'unsupported'}}), flush=True)
                    continue
                print(json.dumps({'jsonrpc': '2.0', 'id': msg['id'], 'result': result}), flush=True)
        while True:
            time.sleep(0.1)
        """
        for kind in AgentKind.allCases { try writeExecutable(kind.rawValue, script, in: fixture) }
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
        verifyThinkingSummary()
        try await verifySwitchWhileStarting(ssh: ssh, profile: profile, fixture: fixture)
        try await verifyRestartAfterStopFailure(ssh: ssh, profile: profile, fixture: fixture)
        try await verifyResumeAfterStop(ssh: ssh, profile: profile, fixture: fixture)
        try await verifySlashCommandWorkspaces(ssh: ssh, profile: profile, fixture: fixture)
        verifyModelSelection(profile: profile)
        verifyClaudeInitializeParsingAndCommands()
        try await verifyNativeCatalogs(ssh: ssh, fixture: fixture)
        try await verifyChatModelLaunch(ssh: ssh, profile: profile, fixture: fixture)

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
            try await verifyNativeCatalogs(ssh: ssh, fixture: fixture)
            print("PASS: PowerShell 命令引用正确，跳过假 python 解释器")
        }

        try await verifyPermissionModes(in: fixture)
        await ssh.cleanup()
    }

    static func writeExecutable(_ name: String, _ source: String, in fixture: URL) throws {
        let cli = fixture.appendingPathComponent(name)
        try Data(source.utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
    }

    @MainActor
    static func verifyModelSelection(profile: HostProfile) {
        let store = isolatedStore()
        var conversation = ConversationItem(hostID: profile.id, projectID: UUID(), title: "模型", agentKind: .claude)
        conversation.magpieModelID = "old/custom-id"
        conversation.thinkingEffort = .high
        store.conversations = [conversation]
        let controller = SessionController()
        controller.selectConversation(id: conversation.id, store: store)
        precondition(controller.chatModelNeedsSelection)
        controller.selectChatModel("custom/claude[1m]", for: conversation.id)
        precondition(!controller.chatModelNeedsSelection && controller.chatModelID == "custom/claude[1m]")
        precondition(controller.chatThinkingEffort == nil)
        precondition(controller.chatPermissionMode == .fullAccess)
        controller.selectPermissionMode(.autoAcceptEdits, for: conversation.id)
        precondition(controller.chatPermissionMode == .autoAcceptEdits && store.conversation(id: conversation.id)?.permissionMode == .autoAcceptEdits)
        controller.selectChatModel(nil, for: conversation.id)
        precondition(controller.chatModelID == nil && store.conversation(id: conversation.id)?.modelID == "default")
        print("PASS: 旧模型可重新选择，自定义 ID 和默认项按对话保存")
    }

    @MainActor
    static func waitForEvent(line: UInt = #line, _ condition: () async -> Bool) async throws {
        for _ in 0..<240 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw SSHError.processFailed("审批夹具未收到第 \(line) 行的预期事件")
    }

    @MainActor
    static func verifyPermissionModes(in fixture: URL) async throws {
        let root = fixture.appendingPathComponent("permissions")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture)
        let script = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
        for kind in AgentKind.allCases { try writeExecutable(kind.rawValue, script, in: root) }
        let ssh = SSHClient(fixture: root)
        let profile = HostProfile(name: "permissions", host: "unused", user: "test", remotePath: root.path)
        let modes: [(AgentPermissionMode, String)] = [
            (.fullAccess, ""), (.supervised, "default"), (.autoAcceptEdits, "acceptEdits"),
        ]
        for kind in AgentKind.allCases {
            let bridge = AgentBridge(ssh: ssh, profile: profile, agentKind: kind)
            for (mode, flag) in modes {
                let events = EventRecorder()
                let onEvent: @Sendable (RemoteAgentEvent) async -> Void = { await events.record($0) }
                let turn: Task<Void, Error>?
                if kind == .codex {
                    turn = Task {
                        try await bridge.runOnce(
                            prompt: "permissions", modelID: "test/codex", effort: .high,
                            permissionMode: mode, onEvent: onEvent
                        )
                    }
                } else {
                    try await bridge.start(permissionMode: mode, onEvent: onEvent)
                    _ = try await bridge.send("permissions")
                    turn = nil
                }
                if mode != .fullAccess {
                    var count = 0
                    if mode != .autoAcceptEdits {
                        try await waitForEvent { await events.approvals.count > count }
                        let edit = await events.approvals[count]
                        precondition(edit.agent == kind && edit.detail.contains("source.swift") && edit.reason == "fixture")
                        await bridge.answerApproval(id: edit.id, option: 0)
                        count += 1
                    }
                    if kind == .grok {
                        try await waitForEvent { await events.approvals.count > count }
                        let outside = await events.approvals[count]
                        precondition(outside.detail.contains("link/outside.swift"))
                        await bridge.answerApproval(id: outside.id, option: outside.options.count - 1)
                        count += 1
                    }
                    try await waitForEvent { await events.approvals.count > count }
                    let command = await events.approvals[count]
                    precondition(command.detail.contains("printf fixture") && command.reason == "fixture")
                    await bridge.answerApproval(id: command.id, option: command.options.count - 1)
                    try await waitForEvent { await events.resolved.count == count + 1 }
                }
                try await waitForEvent { await !events.asks.isEmpty }
                var ask = await events.asks[0]
                if kind == .codex {
                    precondition(ask.requestID == "03" && ask.isBlocking)
                    precondition(ask.questions.map(\.id) == ["confirm", "details"])
                    precondition(ask.current?.header == "确认" && ask.current?.question == "继续吗？")
                    precondition(ask.current?.options == [AgentAskOption(label: "继续", description: "继续处理")])
                    precondition(ask.current?.allowsCustomAnswer == false && ask.current?.multiSelect == false)
                    precondition(ask.questions[1].allowsCustomAnswer && ask.questions[1].isSecret)
                    ask.answers = ["confirm": ["继续"], "details": ["继续", "补充, 原样"]]
                    await bridge.answerAsk(ask)
                    try await waitForEvent { await events.texts.contains("nonblocking fixture waiting") }
                    var nonblocking = await events.asks[1]
                    precondition(nonblocking.requestID == "4" && !nonblocking.isBlocking)
                    precondition(nonblocking.questions.last?.options.isEmpty == true)
                    let done = await events.done
                    precondition(!done, "非阻塞提问在回合完成后仍可作答")
                    nonblocking.answers["confirm"] = ["继续"]
                    await bridge.skipAsk(nonblocking)
                } else {
                    ask.answers = ["继续吗？": ["继续"]]
                    await bridge.answerAsk(ask)
                }
                try await turn?.value
                try await waitForEvent { await events.done }
                let errors = await events.errors
                let texts = await events.texts
                precondition(errors.isEmpty, "\(kind) \(mode): \(errors)")
                precondition(texts.contains("approval fixture passed"), "\(kind) \(mode): \(texts)")
                if mode == .fullAccess {
                    let approvals = await events.approvals
                    precondition(approvals.isEmpty)
                }
                let args = try launchArguments(kind, in: root)
                let full = mode == .fullAccess
                switch kind {
                case .claude:
                    precondition(args.contains("--dangerously-skip-permissions") == full)
                    precondition(args.contains("--permission-mode") == !full)
                    precondition(args.contains("--permission-prompt-tool") && args.contains("stdio"))
                    if !full { precondition(args[args.firstIndex(of: "--permission-mode")! + 1] == flag) }
                    if mode != .fullAccess { precondition(args.contains("--resume"), "改权限后保留 Claude 上下文") }
                case .grok:
                    precondition(args.contains("--always-approve") == full)
                    precondition(args.contains("--permission-mode") == !full)
                    precondition(args.contains("agent") && args.last == "stdio" && args.contains("--no-leader"))
                    if !full {
                        let index = args.firstIndex(of: "--permission-mode")!
                        precondition(args[index + 1] == flag && index < args.firstIndex(of: "agent")!)
                    }
                case .codex:
                    precondition(args.prefix(3) == ["app-server", "--listen", "stdio://"])
                    precondition(args.contains("approvals_reviewer=user"))
                    precondition(args.contains("features.default_mode_request_user_input=true"))
                    precondition(!args.contains("--ask-for-approval"))
                    precondition(!args.contains("approvals_reviewer=auto_review"))
                    if full {
                        precondition(args.contains("approval_policy=never"))
                        precondition(args.contains("sandbox_mode=\"danger-full-access\""))
                    } else {
                        if mode == .supervised {
                            precondition(args.contains("approval_policy=untrusted"))
                            precondition(args.contains("sandbox_mode=\"read-only\""))
                            precondition(!args.contains("sandbox_workspace_write.network_access=true"))
                        } else {
                            precondition(mode == .autoAcceptEdits)
                            precondition(args.contains("approval_policy=on-request"))
                            precondition(args.contains("sandbox_mode=\"workspace-write\""))
                            precondition(args.contains("sandbox_workspace_write.network_access=true"))
                        }
                    }
                }
            }
            let stopped = await bridge.stop()
            precondition(stopped)
        }

        let codex = AgentBridge(ssh: ssh, profile: profile, agentKind: .codex)
        let events = EventRecorder()
        let turn = Task {
            try await codex.runOnce(prompt: "stop with approval", modelID: "test/codex", permissionMode: .supervised) {
                await events.record($0)
            }
        }
        try await waitForEvent { await events.approvals.count == 1 }
        let stopped = await codex.stop()
        precondition(stopped)
        do {
            try await turn.value
            preconditionFailure("审批中的回合应当取消")
        } catch is CancellationError {}

        try await verifyApprovalSurvivesConversationSwitch(profile: profile, root: root)

        let onlyArgv = root.appendingPathComponent("only-argv")
        try Data().write(to: onlyArgv)
        let claude = AgentBridge(ssh: ssh, profile: profile, agentKind: .claude)
        for (mode, flag) in modes {
            try await claude.runOnce(prompt: "argv", permissionMode: mode) { _ in }
            let args = try launchArguments(.claude, in: root)
            precondition(args.contains("--dangerously-skip-permissions") == (mode == .fullAccess))
            if mode != .fullAccess { precondition(args[args.firstIndex(of: "--permission-mode")! + 1] == flag) }
        }
        print("PASS: 三种 Agent 的权限 argv、双向审批、提问、下轮换档和取消")
    }

    @MainActor
    static func verifyApprovalSurvivesConversationSwitch(profile: HostProfile, root: URL) async throws {
        let store = HostStore(directory: root.appendingPathComponent("store"))
        let project = ProjectItem(hostID: profile.id, name: "权限测试", remotePath: root.path)
        store.hosts = [profile]
        store.projects = [project]
        let first = store.createConversation(hostID: profile.id, projectID: project.id, agentKind: .codex)
        let second = store.createConversation(hostID: profile.id, projectID: project.id, agentKind: .codex)
        let controller = SessionController()
        controller.selectConversation(id: first.id, store: store)
        controller.selectChatModel("test/codex", for: first.id)
        controller.selectPermissionMode(.supervised, for: first.id)
        try await waitForEvent { !controller.isPreparingConversation && controller.bridge != nil }
        let turn = Task { await controller.sendPrompt("permissions") }
        try await waitForEvent { controller.pendingPrompts.first?.approvalID != nil }
        let editID = controller.pendingPrompts.first!.approvalID!

        controller.selectConversation(id: second.id, store: store)
        precondition(controller.pendingPrompts.isEmpty && controller.sidebarAttention(for: first.id) == .ask)
        controller.selectConversation(id: first.id, store: store)
        precondition(controller.pendingPrompts.first?.approvalID == editID)
        controller.selectPermissionMode(.fullAccess, for: first.id)
        controller.answerApproval(id: editID, option: 0)

        try await waitForEvent {
            guard let id = controller.pendingPrompts.first?.approvalID else { return false }
            return id != editID
        }
        guard case .approval(let command) = controller.pendingPrompts.first else {
            preconditionFailure("同一轮应继续使用监督权限")
        }
        controller.answerApproval(id: command.id, option: command.options.count - 1)
        try await answerCodexFixtureQuestions(controller)
        await turn.value
        precondition(controller.pendingPrompts.isEmpty)
        precondition(controller.chatMessages.contains { $0.text.contains("approval fixture passed") })
        precondition(!controller.chatMessages.contains { $0.isError && !$0.text.contains("解析 Codex 提问失败") })

        let nextTurn = Task { await controller.sendPrompt("next turn") }
        try await answerCodexFixtureQuestions(controller)
        await nextTurn.value
        let args = try launchArguments(.codex, in: root)
        precondition(args.first == "app-server" && args.contains("approval_policy=never"))
        precondition(args.contains("sandbox_mode=\"danger-full-access\""))
    }

    @MainActor
    static func answerCodexFixtureQuestions(_ controller: SessionController) async throws {
        try await waitForEvent { controller.pendingAsk?.requestID == "03" }
        precondition(controller.pendingAsk?.current?.id == "confirm")
        controller.answerAsk(["继续"])
        precondition(controller.pendingAsk?.current?.id == "details")
        precondition(controller.pendingAsk?.answers == ["confirm": ["继续"]])
        controller.answerAsk(["继续", "补充, 原样"])

        try await waitForEvent { controller.pendingAsk?.requestID == "4" }
        controller.answerAsk(["继续"])
        precondition(controller.pendingAsk?.current?.id == "details")
        controller.skipAsk()
    }

    static func verifyClaudeInitializeParsingAndCommands() {
        let noisyOutput = [
            "warmup banner line",
            #"{"type":"system","subtype":"hook_started","hook_id":"1"}"#,
            #"{"type":"system","subtype":"hook_response","hook_id":"1","stdout":"ok"}"#,
            #"{"type":"control_response","response":{"subtype":"success","request_id":"2","response":{"models":[{"value":"wrong/request-id"}]}}}"#,
            #"{"type":"control_response","response":{"subtype":"error","request_id":"1","error":"denied"}}"#,
            #"{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{"models":["#,
        ].joined(separator: "\r\n")
        precondition(AgentModelCatalog.parseClaudeInitializeModels(noisyOutput).isEmpty, "截断或不匹配的 control_response 必须返回空")

        let payload = [
            "non-json noise",
            #"{"type":"system","subtype":"hook_started","hook_id":"h1"}"#,
            #"{"type":"system","subtype":"hook_response","hook_id":"h1","stdout":"ready"}"#,
            #"{"type":"control_response","response":{"subtype":"success","request_id":"99","response":{"models":[{"value":"ignored/wrong-id"}]}}}"#,
            #"{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{"models":[{"value":"default","resolvedModel":"vendor/default-only","displayName":"Default (recommended)"},{"value":"-bad","displayName":"Flag"},{"value":"has space","displayName":"Space"},{"value":"opus","resolvedModel":"vendor/explicit-later","displayName":"Opus Alias","supportsEffort":true,"supportedEffortLevels":["low","high","high","ultra"]},{"value":"auto/claude-opus-5[1m]","resolvedModel":"auto/claude-opus-5","displayName":"Claude Opus 5 · routing group","supportsEffort":true,"supportedEffortLevels":["low","medium","high"]},{"value":"auto/claude-opus-5[1m]","resolvedModel":"auto/claude-opus-5","displayName":"Duplicate Entry"},{"value":"auto/no-effort","resolvedModel":"default","displayName":"   ","supportsEffort":false,"supportedEffortLevels":["high"]},{"value":"auto/bad-resolved","resolvedModel":"-bad-resolved","displayName":"Bad Resolved","supportsEffort":true},{"value":"vendor/explicit-later","resolvedModel":"vendor/explicit-later","displayName":"Explicit Later"}]}}}"#,
        ].joined(separator: "\r\n")
        let parsed = AgentModelCatalog.parseClaudeInitializeModels(payload)
        precondition(
            parsed.map(\.id) == [
                "opus",
                "auto/claude-opus-5[1m]",
                "auto/claude-opus-5",
                "auto/no-effort",
                "auto/bad-resolved",
                "vendor/explicit-later",
            ],
            "parsed ids mismatch: \(parsed.map(\.id))"
        )
        precondition(parsed[0].title == "Opus Alias" && parsed[0].efforts == [.low, .high])
        precondition(parsed[1].title == "Claude Opus 5 · routing group" && parsed[1].efforts == [.low, .medium, .high])
        precondition(parsed[2].title == "auto/claude-opus-5" && parsed[2].efforts == [.low, .medium, .high])
        precondition(parsed[3].title == "auto/no-effort" && parsed[3].efforts == [])
        precondition(parsed[4].title == "Bad Resolved" && parsed[4].efforts == nil)
        precondition(parsed[5].title == "Explicit Later" && parsed[5].efforts == nil)
        precondition(AgentModelCatalog.parseClaudeInitializeModels("").isEmpty)
        precondition(AgentModelCatalog.parseClaudeInitializeModels(#"{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{"models":[]}}}"#).isEmpty)

        // 命令构造与 Unix / PowerShell 引号转义检查
        let unixPrimary = AgentModelCatalog.claudeInitializeCommand(
            flags: AgentModelCatalog.claudeInitializePrimaryFlags, kind: .unix
        )
        precondition(unixPrimary == "claude '-p' '--input-format' 'stream-json' '--output-format' 'stream-json' '--verbose' '--no-session-persistence' '--strict-mcp-config'")
        let unixFallback = AgentModelCatalog.claudeInitializeCommand(
            flags: AgentModelCatalog.claudeInitializeFallbackFlags, kind: .unix
        )
        precondition(unixFallback == "claude '-p' '--input-format' 'stream-json' '--output-format' 'stream-json' '--verbose'")
        let psPrimary = AgentModelCatalog.claudeInitializeCommand(
            flags: AgentModelCatalog.claudeInitializePrimaryFlags, kind: .powershell
        )
        precondition(psPrimary == unixPrimary + AgentModelCatalog.powerShellExitSuffix)
        let unixQuoted = AgentModelCatalog.claudeInitializeCommand(flags: ["a'b c"], kind: .unix)
        let psQuoted = AgentModelCatalog.claudeInitializeCommand(flags: ["a'b c"], kind: .powershell)
        precondition(unixQuoted == #"claude 'a'\''b c'"#)
        precondition(psQuoted == "claude 'a''b c'" + AgentModelCatalog.powerShellExitSuffix)
        let wrappedUnix = ShellQuoting.wrapLoginShell(unixPrimary, kind: .unix)
        let wrappedPS = ShellQuoting.wrapLoginShell(psPrimary, kind: .powershell)
        precondition(wrappedUnix.hasPrefix("bash -lc '") && !wrappedUnix.contains("magpie"))
        precondition(wrappedPS.contains(AgentModelCatalog.powerShellExitSuffix) && !wrappedPS.contains("magpie"))

        // 回退条件检查
        precondition(!AgentModelCatalog.shouldRetryClaudeInitializeWithFallbackFlags(after: CancellationError()))
        precondition(!AgentModelCatalog.shouldRetryClaudeInitializeWithFallbackFlags(after: SSHError.timeout))
        precondition(!AgentModelCatalog.shouldRetryClaudeInitializeWithFallbackFlags(after: SSHError.notConnected("host")))
        precondition(!AgentModelCatalog.shouldRetryClaudeInitializeWithFallbackFlags(after: SSHError.commandFailed(exit: 127, stderr: "bash: claude: command not found")))
        precondition(!AgentModelCatalog.shouldRetryClaudeInitializeWithFallbackFlags(after: SSHError.commandFailed(exit: 255, stderr: "Connection closed")))
        precondition(!AgentModelCatalog.shouldRetryClaudeInitializeWithFallbackFlags(after: SSHError.commandFailed(exit: 1, stderr: "The term 'claude' is not recognized as a name of a cmdlet")))
        precondition(!AgentModelCatalog.shouldRetryClaudeInitializeWithFallbackFlags(after: SSHError.commandFailed(exit: 1, stderr: "claude : The term 'claude' is not recognized as the name of a cmdlet.\n+ claude '-p' '--strict-mcp-config'")))
        precondition(AgentModelCatalog.shouldRetryClaudeInitializeWithFallbackFlags(after: SSHError.commandFailed(exit: 1, stderr: "error: unknown option '--strict-mcp-config'")))
        precondition(AgentModelCatalog.shouldRetryClaudeInitializeWithFallbackFlags(after: SSHError.commandFailed(exit: 2, stderr: "unrecognized flag")))
        print("PASS: Claude initialize control_response 解析、去重展开与 Unix/PowerShell 命令构造")
    }

    static func readClaudeInitCalls(in fixture: URL) throws -> [[String]] {
        let file = fixture.appendingPathComponent("claude.init-calls.jsonl")
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let content = try String(contentsOf: file, encoding: .utf8)
        return try content.split(whereSeparator: \.isNewline).map {
            try JSONDecoder().decode([String].self, from: Data($0.utf8))
        }
    }

    static func resetClaudeInitState(mode: String, in fixture: URL) throws {
        try? FileManager.default.removeItem(at: fixture.appendingPathComponent("claude.init-calls.jsonl"))
        try mode.write(to: fixture.appendingPathComponent("claude-init-mode"), atomically: true, encoding: .utf8)
    }

    static func verifyNativeCatalogs(ssh: SSHClient, fixture: URL) async throws {
        let catalog = AgentModelCatalog(ssh: ssh, workdir: fixture.path)
        let isPowerShell = await ssh.shellKind == .powershell
        let aliases = Array(AgentKind.claudeModelAliases.dropFirst())
        let folder = fixture.appendingPathComponent("claude config/cache")
        let cache = folder.appendingPathComponent("gateway-models.json")

        // 1. 原生 initialize 探测成功：噪声/hook 容忍、default 过滤、第三方 [1m] + resolvedModel 展开去重、模型级思考档位
        try resetClaudeInitState(mode: "success", in: fixture)
        let probed = try await catalog.models(for: .claude)
        precondition(
            probed.map(\.id) == [
                "auto/claude-opus-5[1m]",
                "auto/claude-opus-5",
                "auto/gpt-5.6-luna",
                "thirking-api/deepseek-v4.1-flash[1m]",
                "opus",
            ],
            "unexpected probed models: \(probed.map(\.id))"
        )
        precondition(probed[0].title == "Claude Opus 5" && probed[1].title == "auto/claude-opus-5")
        precondition(probed[2].title == "GPT-5.6 Luna" && probed[3].title == "DeepSeek V4.1 Flash")
        let successCalls = try readClaudeInitCalls(in: fixture)
        precondition(successCalls == [AgentModelCatalog.claudeInitializePrimaryFlags], "主命令成功时不应多跑回退命令")
        let defaultClaudeEfforts = await catalog.thinkingEfforts(for: .claude, modelID: nil)
        precondition(defaultClaudeEfforts == [.low, .medium, .high, .xhigh, .max])
        let scopedEfforts = await catalog.thinkingEfforts(for: .claude, modelID: "auto/claude-opus-5[1m]")
        precondition(scopedEfforts == [.low, .medium, .high])
        if !isPowerShell {
            let expandedEfforts = await catalog.thinkingEfforts(for: .claude, modelID: "auto/claude-opus-5")
            precondition(expandedEfforts == [.low, .medium, .high])
            let disabledEfforts = await catalog.thinkingEfforts(for: .claude, modelID: "auto/gpt-5.6-luna")
            precondition(disabledEfforts.isEmpty)
            let manualEfforts = await catalog.thinkingEfforts(for: .claude, modelID: "manual/unknown")
            precondition(manualEfforts == [.low, .medium, .high, .xhigh, .max])
        }

        // 2. 旧版 CLI 不支持新 flag 时自动回退基础参数
        try resetClaudeInitState(mode: "legacy-flags", in: fixture)
        let legacyProbed = try await catalog.models(for: .claude)
        precondition(legacyProbed.map(\.id) == ["legacy/pro[1m]", "legacy/pro"])
        precondition(legacyProbed[0].title == "Legacy Pro" && legacyProbed[1].title == "legacy/pro")
        let legacyCalls = try readClaudeInitCalls(in: fixture)
        precondition(
            legacyCalls == [AgentModelCatalog.claudeInitializePrimaryFlags, AgentModelCatalog.claudeInitializeFallbackFlags],
            "不支持新 flag 时应先主命令再基础命令: \(legacyCalls)"
        )

        // 3. initialize 空输出时平滑降级至旧别名与网关缓存（且不额外重试基础参数）
        try resetClaudeInitState(mode: "empty", in: fixture)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let contents = #"{"fetchedAt":123,"models":[{"id":"fable"},{"id":"gateway/claude-test","display_name":"Gateway Claude"}]}"#
        if !isPowerShell {
            try? FileManager.default.removeItem(at: cache)
            let uncached = try await catalog.models(for: .claude)
            precondition(uncached.map(\.id) == aliases)
            let emptyCalls = try readClaudeInitCalls(in: fixture)
            precondition(emptyCalls == [AgentModelCatalog.claudeInitializePrimaryFlags], "主命令退出 0 且无未知选项提示时不应重复启动")
        }
        try contents.write(to: cache, atomically: true, encoding: .utf8)
        let emptyWithCache = try await catalog.models(for: .claude)
        precondition(emptyWithCache.map(\.id) == aliases + ["gateway/claude-test"])
        precondition(emptyWithCache.last?.title == "Gateway Claude")
        if isPowerShell {
            let emptyCalls = try readClaudeInitCalls(in: fixture)
            precondition(emptyCalls == [AgentModelCatalog.claudeInitializePrimaryFlags])
        }

        // 4. initialize 失败时尝试基础参数后平滑降级至旧别名与网关缓存
        try resetClaudeInitState(mode: "fail", in: fixture)
        let failedWithCache = try await catalog.models(for: .claude)
        precondition(failedWithCache.map(\.id) == aliases + ["gateway/claude-test"])
        let failCalls = try readClaudeInitCalls(in: fixture)
        precondition(failCalls == [AgentModelCatalog.claudeInitializePrimaryFlags, AgentModelCatalog.claudeInitializeFallbackFlags])

        // 5. 命令不存在时跳过基础参数重试，直接降级；PowerShell 下缺失命令必须返回非 0
        if isPowerShell {
            do {
                _ = try await ssh.run("kingagent-missing-claude-cli-test" + AgentModelCatalog.powerShellExitSuffix, cwd: fixture.path, timeout: 10)
                preconditionFailure("PowerShell 缺失命令时尾缀必须返回非 0")
            } catch let error as SSHError {
                precondition(!AgentModelCatalog.shouldRetryClaudeInitializeWithFallbackFlags(after: error))
            }
        } else {
            try resetClaudeInitState(mode: "not-found", in: fixture)
            let missingWithCache = try await catalog.models(for: .claude)
            precondition(missingWithCache.map(\.id) == aliases + ["gateway/claude-test"])
            let missingCalls = try readClaudeInitCalls(in: fixture)
            precondition(missingCalls == [AgentModelCatalog.claudeInitializePrimaryFlags])
        }

        // 6. 已取消任务不能被降级逻辑吞掉
        let cancelledTask = Task { () async throws -> [AgentModelCatalog.Model] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await catalog.models(for: .claude)
        }
        do {
            _ = try await cancelledTask.value
            preconditionFailure("已取消的模型探测不应返回降级列表")
        } catch is CancellationError { }

        let grok = try await catalog.models(for: .grok)
        precondition(grok.map(\.id) == ["test/default", "test/picked", "configured/prefix@grok"])
        let grokEfforts = await catalog.thinkingEfforts(for: .grok, modelID: "test/picked")
        precondition(grokEfforts == [.none, .minimal, .low, .medium, .high, .xhigh, .max])
        print("PASS: Claude initialize 探测与降级、Grok 文本模型列表和原生思考档位")
    }

    static func launchArguments(_ agent: AgentKind, in fixture: URL) throws -> [String] {
        try JSONDecoder().decode([String].self, from: Data(contentsOf: fixture.appendingPathComponent(agent.rawValue + ".launch")))
    }

    static func verifyCodexModel(ssh: SSHClient, profile: HostProfile, fixture: URL) async throws {
        let catalog = AgentModelCatalog(ssh: ssh, workdir: fixture.path)
        let models = try await catalog.models(for: .codex)
        precondition(models.map(\.id) == ["test/codex"] && models.first?.title == "Fixture Codex")
        let efforts = await catalog.thinkingEfforts(for: .codex, modelID: "test/codex")
        precondition(efforts == [.none, .low, .high, .ultra])
        let codex = AgentBridge(ssh: ssh, profile: profile, agentKind: .codex)
        let events = EventRecorder()
        try await codex.runOnce(prompt: "fixture", modelID: "test/codex", effort: .high) { await events.record($0) }
        let successErrors = await events.errors
        precondition(successErrors.isEmpty)
        let args = try launchArguments(.codex, in: fixture)
        precondition(args.prefix(3) == ["app-server", "--listen", "stdio://"])
        precondition(args.contains("approval_policy=never"))
        precondition(args.contains("sandbox_mode=\"danger-full-access\""))
        precondition(args.contains("model_reasoning_effort=\"high\""))
        precondition(!args.contains { $0.contains("model_provider") || $0.contains("bearer_token") })
        try await codex.runOnce(prompt: "fixture", modelID: "test/unavailable") { await events.record($0) }
        let failureErrors = await events.errors
        precondition(failureErrors == ["选定模型不可用"])
    }

    static func verifyChatModelLaunch(ssh: SSHClient, profile: HostProfile, fixture: URL) async throws {
        try await verifyCodexModel(ssh: ssh, profile: profile, fixture: fixture)
        let claude = AgentBridge(ssh: ssh, profile: profile, agentKind: .claude)
        try await claude.start(modelID: "test/first") { _ in }
        let sessionID = await claude.activeSessionId
        let customID = "test/next'[1m]"
        try await claude.start(modelID: customID, effort: .low) { _ in }
        let resumedID = await claude.activeSessionId
        precondition(sessionID != nil && sessionID == resumedID)
        let switched = try launchArguments(.claude, in: fixture)
        precondition(switched.contains(customID) && switched.contains("--resume"))
        precondition(switched.contains("--effort") && switched.contains("low"))
        try await claude.start(modelID: customID, effort: .high) { _ in }
        let effortOnly = try launchArguments(.claude, in: fixture)
        precondition(effortOnly.contains("high") && effortOnly.contains("--resume"))
        try await claude.start(modelID: "default") { _ in }
        let reset = try launchArguments(.claude, in: fixture)
        precondition(reset.contains("default") && reset.contains("--resume") && !reset.contains("--effort"))
        await claude.stop()

        let grok = AgentBridge(ssh: ssh, profile: profile, agentKind: .grok)
        try await grok.start(workdir: fixture.path, modelID: "test/first") { _ in }
        try await grok.start(workdir: fixture.path, modelID: "test/picked", effort: .high) { _ in }
        let args = try launchArguments(.grok, in: fixture)
        precondition(args.contains("test/picked") && args.contains("--effort") && args.contains("high"))
        precondition(args.contains("stdio") && !args.contains("--reasoning-effort"))
        try await grok.start(workdir: fixture.path, modelID: "test/picked") { _ in }
        let updates = try String(contentsOf: fixture.appendingPathComponent("grok.settings"), encoding: .utf8)
        let applied = try updates.split(whereSeparator: \.isNewline).map {
            try JSONDecoder().decode([String: String].self, from: Data($0.utf8))
        }
        precondition(applied.contains { $0["modelId"] == "test/picked" })
        precondition(applied.contains { $0["configId"] == "reasoning_effort" && $0["value"] == "high" })
        try await grok.start(workdir: fixture.path) { _ in }
        let grokDefault = try launchArguments(.grok, in: fixture)
        precondition(!grokDefault.contains("--model") && !grokDefault.contains("--effort"))
        let restored = try String(contentsOf: fixture.appendingPathComponent("grok.settings"), encoding: .utf8)
        let last = try restored.split(whereSeparator: \.isNewline).suffix(2).map {
            try JSONDecoder().decode([String: String].self, from: Data($0.utf8))
        }
        precondition(last.first?["value"] == "test/default")
        precondition(last.last?["configId"] == "reasoning_effort" && last.last?["value"] == "low")
        await grok.stop()
        print("PASS: 三种 Agent 使用原生启动参数，保留 Claude 环境并同步 Grok ACP 选择")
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
            if controller.pendingAsk != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(controller.pendingAsk?.current?.question == "继续吗？")
        controller.answerAsk(["暂不"])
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

    static func verifyThinkingSummary() {
        // 空串、纯空白、纯 Markdown 装饰符号
        precondition(!ThinkingSummary.hasContent(""))
        precondition(!ThinkingSummary.hasContent("   \n\t\r\n  "))
        precondition(ThinkingSummary.extract("") == nil)
        precondition(ThinkingSummary.extract("   \n\t\r\n  ") == nil)
        precondition(ThinkingSummary.hasContent("**"))
        precondition(ThinkingSummary.extract("**") == nil)
        precondition(ThinkingSummary.extract("### ") == nil)
        precondition(ThinkingSummary.extract("## ###") == nil)
        precondition(ThinkingSummary.extract("## C# 编译器") == "C# 编译器")
        precondition(ThinkingSummary.extract("---\n***\n___") == nil)
        precondition(ThinkingSummary.extract("> - [ ] ") == nil)
        precondition(ThinkingSummary.extract("```swift\n```") == nil)

        // 单行普通文本与空白折叠
        precondition(
            ThinkingSummary.extract("  用户想查看   当前项目的状态 \n") == "用户想查看 当前项目的状态"
        )

        // 行内 Markdown 剥离 + 保留代码标识符下划线、算术/通配星号与普通方括号
        precondition(
            ThinkingSummary.extract(
                "正在 **检查 `ChatView.swift`**、[`SubagentView`](Views/SubagentView.swift)、`__init__.py`、`transcripts/*.json` 与 parent_tool_use_id，保留 2 * 3、2 ** 3 和 array[0]"
            ) == "正在 检查 ChatView.swift、SubagentView、__init__.py、transcripts/*.json 与 parent_tool_use_id，保留 2 * 3、2 ** 3 和 array[0]"
        )
        precondition(
            ThinkingSummary.extract("***重点*** ~~旧方案~~ __强调__ *斜体* _备注_") == "重点 旧方案 强调 斜体 备注"
        )
        precondition(
            ThinkingSummary.extract("1.3.0 发布说明与 -10 像素偏移") == "1.3.0 发布说明与 -10 像素偏移"
        )

        // 多行 Markdown：标题、引用、列表、任务项与代码围栏
        let markdownWithHeading = """
        ## 分析当前实现 ##

        > - [x] 移除 `ThinkingActivityRow` 的展开箭头
        > - [ ] 同步处理 `SubagentView`

        ```swift
        struct ThinkingActivityRow: View {}
        ```
        """
        precondition(ThinkingSummary.extract(markdownWithHeading) == "分析当前实现")

        let listWithoutHeading = """
        > - [x] 移除 `chevron.right`
        > 1. 保留 `transcripts/<uuid>.json` 格式
        """
        precondition(
            ThinkingSummary.extract(listWithoutHeading) == "移除 chevron.right 保留 transcripts/<uuid>.json 格式"
        )

        // 仅含代码围栏时回退到首个有效代码行
        let codeOnly = """
        ```swift
        // inspect ThinkingActivityRow
        let x = 1
        ```
        """
        precondition(ThinkingSummary.extract(codeOnly) == "// inspect ThinkingActivityRow")

        // Codex 多段粗体标题 reasoning summary：优先取最新粗体标题
        let codexMultiSection = """
        **Inspecting the codebase**

        Found `ThinkingActivityRow` in `ChatView.swift`.

        **Designing summary extraction**

        Strip markdown markers and render a single line.
        """
        precondition(ThinkingSummary.extract(codexMultiSection) == "Designing summary extraction")

        let codexConsecutiveHeadings = """
        **Inspecting the codebase**
        **Designing summary extraction**
        """
        precondition(ThinkingSummary.extract(codexConsecutiveHeadings) == "Designing summary extraction")

        // 标题后已推进到多段正文时，跟踪最新一段正文而非停留在旧标题
        let progressedPastHeading = """
        **排查思路**

        第一步检查 ChatView.swift。

        第二步检查 SubagentView.swift 并补上纯函数测试。
        """
        precondition(
            ThinkingSummary.extract(progressedPastHeading) == "第二步检查 SubagentView.swift 并补上纯函数测试。"
        )

        // Claude 多段流式思考与未闭合装饰符
        let claudeStreaming = """
        第一段分析用户需求。

        第二段正在 **检查 `ThinkingActivity
        """
        precondition(ThinkingSummary.extract(claudeStreaming) == "第二段正在 检查 ThinkingActivity")

        let streamingTrailingMarkers = """
        **Inspecting the codebase**

        Found `ThinkingActivityRow`.

        **
        """
        precondition(ThinkingSummary.extract(streamingTrailingMarkers) == "Inspecting the codebase")

        // 超长单行截断：严格单行且长度不超限
        let longText = String(repeating: "验证超长思考摘要截断行为 ", count: 30)
        let truncated = ThinkingSummary.extract(longText, maxLength: 60)
        precondition(truncated != nil)
        precondition(truncated!.count <= 60, "截断后长度不应超过上限")
        precondition(truncated!.hasSuffix("…"), "截断结果应以省略号结尾")
        precondition(!truncated!.contains("\n"), "摘要必须是严格单行")
        precondition(!truncated!.hasSuffix(" …"), "省略号前不应残留空白")

        print("PASS: ThinkingSummary 摘要提取覆盖空白、Markdown、流式分段与超长截断")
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
        precondition(launch.contains("--resume") && !launch.contains("--model") && !launch.contains("--effort"))
        controller.bridge = bridge
        await controller.startPersistentClaude()
        controller.selectThinkingEffort(.high, for: conversation.id)
        await ssh.setFailNextStop()
        await controller.sendPrompt("对话思考强度已更改")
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
