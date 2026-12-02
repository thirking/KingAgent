import Foundation

/// 每次启动使用独立标识。停止通过另一条 SSH 命令终止远端进程组，不能依赖本地 ssh 的 SIGINT。
enum RemoteAgentProcess {
    static func launchCommand(_ command: String, id: UUID, kind: RemoteShellKind) -> String {
        pythonCommand(arguments: ["start", id.uuidString, Data(command.utf8).base64EncodedString()], kind: kind)
    }

    static func stopCommand(id: UUID, kind: RemoteShellKind) -> String {
        pythonCommand(arguments: ["stop", id.uuidString], kind: kind)
    }

    /// 扫一遍 `~/.kingagent/runs`，停掉 state.json 里还记着 pid 的上次运行。
    static func reapCommand(kind: RemoteShellKind) -> String {
        pythonCommand(arguments: ["reap"], kind: kind)
    }

    static func projectPathCheck(root: String, paths: [String], kind: RemoteShellKind) -> String {
        // Compare the resolved paths on the host, including links and junctions.
        let script = """
        import pathlib, sys

        def resolve(path):
            try:
                return path.resolve(strict=True)
            except FileNotFoundError:
                if path.is_symlink() or path == path.parent or path.name == '..':
                    raise
                return resolve(path.parent) / path.name

        root = pathlib.Path(sys.argv[1]).resolve(strict=True)
        for name in sys.argv[2:]:
            target = resolve(root / name)
            if len(target.parts) <= len(root.parts) or target.parts[:len(root.parts)] != root.parts:
                sys.exit(1)
        """
        return pythonCommand(arguments: [root] + paths, kind: kind, script: script)
    }

    private static func pythonCommand(
        arguments: [String], kind: RemoteShellKind, script: String = supervisor
    ) -> String {
        let code = "import base64;exec(base64.b64decode('\(Data(script.utf8).base64EncodedString())'))"
        let quote = kind == .powershell ? ShellQuoting.psQuote : ShellQuoting.quote
        let args = (["-u", "-c", code] + arguments).map(quote).joined(separator: " ")
        switch kind {
        case .unix:
            return "exec python3 \(args)"
        case .powershell:
            // WindowsApps 的 python.exe 占位别名可能返回成功却不执行，必须核对实际输出。
            return """
            $kgExe = $null
            $kgRest = @()
            foreach ($kgCandidate in @(@('python'), @('python3'), @('py','-3'))) {
              if (-not (Get-Command $kgCandidate[0] -ErrorAction SilentlyContinue)) { continue }
              $kgRest = @()
              if ($kgCandidate.Length -gt 1) { $kgRest = @('-3') }
              $kgProbe = & $kgCandidate[0] @kgRest -c "print('__KINGAGENT_PROCESS_PYTHON__')" 2>$null
              if ($kgProbe -contains '__KINGAGENT_PROCESS_PYTHON__') { $kgExe = $kgCandidate[0]; break }
            }
            if ($null -eq $kgExe) { Write-Error 'remote host has no working python interpreter'; exit 1 }
            & $kgExe @kgRest \(args)
            exit $LASTEXITCODE
            """
        }
    }

    // stdout / stdin 直接继承，不中转协议数据。锁覆盖「检查取消 → 启动 → 登记 PID」，
    // 因此停止发生在 SSH 命令真正落地之前时，也不会稍后冒出一个新 Agent。
    static let supervisor = #"""
import base64, contextlib, json, os, pathlib, signal, stat, subprocess, sys, time
action = sys.argv[1]
token = ''
root = pathlib.Path.home()
state_path = root / 'state.json'

def activate(token_value):
    # 共享临时目录可被其他用户预建或替换；状态只放进当前用户拥有的私有目录。
    global token, root, state_path, job_name
    token = token_value
    root = pathlib.Path.home()
    for part in ('.kingagent', 'runs', token):
        root = root / part
        root.mkdir(exist_ok=True, mode=0o700)
        info = root.lstat()
        if not stat.S_ISDIR(info.st_mode):
            raise RuntimeError('Agent state path is not a directory: ' + str(root))
        if os.name != 'nt' and (info.st_uid != os.getuid() or info.st_mode & 0o077):
            raise RuntimeError('Agent state directory must be private: ' + str(root))
    state_path = root / 'state.json'
    if os.name == 'nt':
        job_name = 'Local\\KingAgent-' + token

@contextlib.contextmanager
def locked():
    with open(root / 'lock', 'a+b') as lock:
        if os.name == 'nt':
            import msvcrt
            lock.seek(0)
            lock.write(b'0')
            lock.flush()
            lock.seek(0)
            msvcrt.locking(lock.fileno(), msvcrt.LK_LOCK, 1)
        else:
            import fcntl
            fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            yield
        finally:
            if os.name == 'nt':
                lock.seek(0)
                msvcrt.locking(lock.fileno(), msvcrt.LK_UNLCK, 1)
            else:
                fcntl.flock(lock, fcntl.LOCK_UN)

def read_state():
    return json.loads(state_path.read_text()) if state_path.exists() else {}

def write_state(state):
    state_path.write_text(json.dumps(state))

windows_job = None
windows_gate = None
if os.name == 'nt':
    import ctypes
    from ctypes import wintypes

    class BasicLimits(ctypes.Structure):
        _fields_ = [('processTime', ctypes.c_int64), ('jobTime', ctypes.c_int64),
                    ('flags', wintypes.DWORD), ('minWorkingSet', ctypes.c_size_t),
                    ('maxWorkingSet', ctypes.c_size_t), ('activeProcesses', wintypes.DWORD),
                    ('affinity', ctypes.c_size_t), ('priority', wintypes.DWORD),
                    ('scheduling', wintypes.DWORD)]

    class ExtendedLimits(ctypes.Structure):
        _fields_ = [('basic', BasicLimits), ('io', ctypes.c_uint64 * 6),
                    ('processMemory', ctypes.c_size_t), ('jobMemory', ctypes.c_size_t),
                    ('peakProcessMemory', ctypes.c_size_t), ('peakJobMemory', ctypes.c_size_t)]

    kernel = ctypes.WinDLL('kernel32', use_last_error=True)
    signatures = {
        'CreateJobObjectW': ([ctypes.c_void_p, wintypes.LPCWSTR], wintypes.HANDLE),
        'OpenJobObjectW': ([wintypes.DWORD, wintypes.BOOL, wintypes.LPCWSTR], wintypes.HANDLE),
        'SetInformationJobObject': ([wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD], wintypes.BOOL),
        'AssignProcessToJobObject': ([wintypes.HANDLE, wintypes.HANDLE], wintypes.BOOL),
        'TerminateJobObject': ([wintypes.HANDLE, wintypes.UINT], wintypes.BOOL),
        'CreateEventW': ([ctypes.c_void_p, wintypes.BOOL, wintypes.BOOL, wintypes.LPCWSTR], wintypes.HANDLE),
        'SetEvent': ([wintypes.HANDLE], wintypes.BOOL),
        'CloseHandle': ([wintypes.HANDLE], wintypes.BOOL),
    }
    for name, (arguments, result) in signatures.items():
        function = getattr(kernel, name)
        function.argtypes, function.restype = arguments, result
    job_name = ''

    def launch_windows(command):
        global windows_job, windows_gate
        windows_job = kernel.CreateJobObjectW(None, job_name)
        if not windows_job:
            raise ctypes.WinError(ctypes.get_last_error())
        limits = ExtendedLimits()
        limits.basic.flags = 0x2000  # JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        if not kernel.SetInformationJobObject(windows_job, 9, ctypes.byref(limits), ctypes.sizeof(limits)):
            raise ctypes.WinError(ctypes.get_last_error())
        gate_name = job_name + '-ready'
        windows_gate = kernel.CreateEventW(None, True, False, gate_name)
        if not windows_gate:
            raise ctypes.WinError(ctypes.get_last_error())
        child = None
        try:
            # 先让 PowerShell 等待，再归入 Job，最后放行，避免工具抢在归组前启动。
            gated = "$kgReady = [Threading.EventWaitHandle]::OpenExisting('" + gate_name + "'); "
            gated += '$null = $kgReady.WaitOne(); $kgReady.Dispose(); ' + command
            child = subprocess.Popen(['powershell.exe', '-NoLogo', '-NoProfile', '-Command', gated],
                                     creationflags=subprocess.CREATE_NEW_PROCESS_GROUP)
            if not kernel.AssignProcessToJobObject(windows_job, int(child._handle)):
                raise ctypes.WinError(ctypes.get_last_error())
            if not kernel.SetEvent(windows_gate):
                raise ctypes.WinError(ctypes.get_last_error())
            return child
        except BaseException:
            if child is not None:
                child.kill()
                child.wait()
            raise


def unix_processes():
    # 环境标识跟随工具继承，父进程先退出、setsid 脱组之后仍能找到本次运行的工具。
    # `axeww -o` 在 BSD ps（macOS）和 procps（Linux）上都能带出环境；`-axo` 只有 macOS 认。
    table = subprocess.check_output(['ps', 'axeww', '-o', 'pid=,ppid=,command='], text=True)
    marker = 'KINGAGENT_RUN_ID=' + token
    return [(int(pid), int(parent), marker in command.split())
            for fields in (row.split(None, 2) for row in table.splitlines()) if len(fields) == 3
            for pid, parent, command in [fields]]


def unix_descendants(pid, frozen):
    # 先冻结父进程再逐层冻结子进程，避免清理时继续派生。
    table = unix_processes()
    pending = {child for child, _, tagged in table if tagged}
    if pid:
        pending.add(pid)
    while pending:
        for current in pending:
            try:
                os.kill(current, signal.SIGSTOP)
                frozen.add(current)
            except ProcessLookupError:
                pass
        table = unix_processes()
        pending = {child for child, parent, tagged in table
                   if (parent in frozen or tagged) and child not in frozen}


def terminate_tree(pid):
    if os.name == 'nt':
        job = kernel.OpenJobObjectW(0x0008, False, job_name)  # JOB_OBJECT_TERMINATE
        if not job:
            if ctypes.get_last_error() == 2:  # Job 已关闭，KILL_ON_JOB_CLOSE 已清理成员。
                return
            raise ctypes.WinError(ctypes.get_last_error())
        try:
            if not kernel.TerminateJobObject(job, 1):
                raise ctypes.WinError(ctypes.get_last_error())
        finally:
            kernel.CloseHandle(job)
    else:
        frozen = set()
        try:
            unix_descendants(pid, frozen)
            # 也覆盖父进程已退出但仍留在原进程组里的工具。
            if pid:
                try:
                    os.killpg(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            for child in frozen:
                try:
                    os.kill(child, signal.SIGKILL)
                except ProcessLookupError:
                    pass
        finally:
            for child in frozen:
                try:
                    os.kill(child, signal.SIGCONT)
                except ProcessLookupError:
                    pass

def perform_stop():
    with locked():
        state = read_state()
        # 保留取消标记，阻止尚未到达远端的旧启动命令。
        state['cancelled'] = True
        write_state(state)
        terminate_tree(state.get('pid'))
        state['pid'] = None
        write_state(state)

def assert_private(path):
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode):
        raise RuntimeError('Agent state path is not a directory: ' + str(path))
    if os.name != 'nt' and (info.st_uid != os.getuid() or info.st_mode & 0o077):
        raise RuntimeError('Agent state directory must be private: ' + str(path))

def reap():
    base = pathlib.Path.home() / '.kingagent'
    if not base.exists() and not base.is_symlink():
        print(json.dumps({'stopped': [], 'failed': []}))
        return
    assert_private(base)
    runs = base / 'runs'
    if not runs.exists() and not runs.is_symlink():
        print(json.dumps({'stopped': [], 'failed': []}))
        return
    assert_private(runs)
    stopped = []
    failed = []
    for child in sorted(runs.iterdir(), key=lambda item: item.name):
        try:
            info = child.lstat()
        except OSError:
            failed.append(child.name)
            continue
        if not stat.S_ISDIR(info.st_mode):
            continue
        marker = child / 'state.json'
        if not marker.exists():
            continue
        try:
            state = json.loads(marker.read_text())
        except Exception:
            failed.append(child.name)
            continue
        if not state.get('pid'):
            continue
        try:
            activate(child.name)
            perform_stop()
            stopped.append(child.name)
        except Exception:
            failed.append(child.name)
    print(json.dumps({'stopped': stopped, 'failed': failed}))

if action == 'reap':
    reap()
    sys.exit(0)

activate(sys.argv[2])

if action == 'stop':
    perform_stop()
    sys.exit(0)

process = None
if os.name != 'nt':
    def interrupted(number, frame):
        raise SystemExit(128 + number)
    for number in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(number, interrupted)
try:
    with locked():
        if read_state().get('cancelled'):
            sys.exit(0)
        command = base64.b64decode(sys.argv[3]).decode()
        if os.name == 'nt':
            process = launch_windows(command)
        else:
            process = subprocess.Popen(['/bin/bash', '-c', command], start_new_session=True,
                                       env={**os.environ, 'KINGAGENT_RUN_ID': token})
        write_state({'pid': process.pid})
    code = process.wait()
finally:
    try:
        if process is not None:
            with locked():
                state = read_state()
                # 正常退出也清理后台工具；Windows Job 不依赖根进程仍然存活。
                terminate_tree(state.get('pid'))
                state['pid'] = None
                write_state(state)
    finally:
        if os.name == 'nt':
            if windows_gate:
                kernel.CloseHandle(windows_gate)
            if windows_job:
                kernel.CloseHandle(windows_job)
sys.exit(code)
"""#
}

/// 启动前读 `~/.kingagent/runs/*/state.json` 的结果。停掉的是上次进程留下的 pid。
enum StaleRunCleanup {
    struct Notice: Equatable, Sendable {
        var text: String
        var isError: Bool
    }

    static func notice(from output: String) -> Notice? {
        guard let object = jsonObject(in: output) else { return nil }
        let failed = strings(object["failed"])
        if !failed.isEmpty {
            return failureNotice("\(failed.count) 个运行目录无法清理")
        }
        let stopped = strings(object["stopped"])
        guard !stopped.isEmpty else { return nil }
        return Notice(
            text: "已停止 \(stopped.count) 个上次退出遗留的远端 Agent，避免恢复会话时两个进程抢同一个会话。",
            isError: false
        )
    }

    static func failureNotice(_ reason: String) -> Notice {
        let detail = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = detail.isEmpty ? "" : "（\(detail)）"
        return Notice(
            text: "清理上次遗留的远端 Agent 失败\(suffix)。继续恢复可能与仍在运行的进程冲突。",
            isError: true
        )
    }

    private static func jsonObject(in output: String) -> [String: Any]? {
        guard let line = output.split(whereSeparator: \.isNewline).last(where: {
            $0.contains("{") && $0.contains("}")
        }) else { return nil }
        guard let data = String(line).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    private static func strings(_ value: Any?) -> [String] {
        value as? [String] ?? []
    }
}
