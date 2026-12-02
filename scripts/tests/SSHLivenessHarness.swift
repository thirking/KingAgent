import Foundation

/// Drives `SSHClient` through a fake `ssh` so a dead ControlMaster can be simulated
/// without a remote host. The fake records every invocation; a live probe must not
/// send `-O exit`, because that tears down every multiplexed session on the socket.
@main
struct SSHLivenessHarness {
    static func main() async {
        do {
            try testTransportClassifier()
            try testInteractiveShellLaunch()
            try testUnselectedHostStaysFailed()
            try await testClient()
            print("PASS: ssh liveness")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }

    private struct Check: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private static func testTransportClassifier() throws {
        try expect(SSHTransportFailure.matches(exit: 255, stderr: "Connection reset by peer"), "连接被重置应视为传输失败")
        try expect(SSHTransportFailure.matches(exit: 255, stderr: "ssh: connect to host port 22: Operation timed out"), "连接超时应视为传输失败")
        try expect(SSHTransportFailure.matches(exit: 255, stderr: "Control socket connect(/tmp/x): No such file or directory"), "控制套接字失效应视为传输失败")
        try expect(!SSHTransportFailure.matches(exit: 1, stderr: "fatal: not a git repository"), "远端命令失败不能当成断线")
        try expect(!SSHTransportFailure.matches(exit: 1, stderr: "build timed out after 30s"), "命令自己的超时文案不能当成断线")
        try expect(!SSHTransportFailure.matches(exit: 255, stderr: "remote tool exited 255"), "没有 ssh 传输特征的 255 不能当成断线")
        try expect(SSHTransportFailure.summary("") == "连接已断开", "空错误要有可读摘要")
        try expect(SSHTransportFailure.summary("Connection reset by peer\nignored") == "Connection reset by peer", "摘要取第一行")
    }

    private static func testInteractiveShellLaunch() throws {
        let unix = ShellQuoting.interactiveShellCommand(in: "~/work/demo", kind: .unix)
        try expect(unix?.contains("cd \"$HOME\"/'work/demo'") == true, "unix 启动命令要进入项目目录")
        try expect(unix?.contains("exec \"${SHELL:-/bin/bash}\" -il") == true, "unix 要换成交互登录 shell，不能把 cd 回显出来")
        try expect(unix?.contains("\\033[2J") == true, "启动前要清屏，避免留下 Last login 和家目录提示符")
        try expect(ShellQuoting.interactiveShellCommand(in: "~", kind: .unix) == nil, "家目录不必再包一层命令")
        try expect(ShellQuoting.interactiveShellCommand(in: "  ", kind: .unix) == nil, "空路径不必再包一层命令")
        let ps = ShellQuoting.interactiveShellCommand(in: "~/work/demo", kind: .powershell)
        try expect(ps?.contains("Set-Location (Join-Path $HOME 'work\\demo')") == true, "powershell 启动命令要进入项目目录")
        try expect(ps?.contains("EnterNestedPrompt()") == true, "powershell 要留在同一个交互会话里")
        try expect(ps?.contains("Clear-Host") == true, "powershell 也要清掉连接横幅")
        print("PASS: 终端启动命令不把 cd 打进会话")
    }

    private static func testUnselectedHostStaysFailed() throws {
        let hidden = HostLinkStatus.resolve(
            isSelected: false,
            isConnected: false,
            isConnecting: false,
            failure: "连接已断开",
            selected: .idle
        )
        try expect(hidden == .failed("连接已断开"), "未选中的主机失败时不能退回灰色")

        let live = HostLinkStatus.resolve(
            isSelected: false,
            isConnected: true,
            isConnecting: false,
            failure: "连接已断开",
            selected: .failed("旧失败")
        )
        try expect(live == .connected, "活着的连接优先于过期的失败记录")

        let reconnecting = HostLinkStatus.resolve(
            isSelected: false,
            isConnected: false,
            isConnecting: true,
            failure: nil,
            selected: .idle
        )
        try expect(reconnecting == .connecting, "重连中的未选中主机应显示连接中")

        let idle = HostLinkStatus.resolve(
            isSelected: false,
            isConnected: false,
            isConnecting: false,
            failure: nil,
            selected: .connected
        )
        try expect(idle == .idle, "没连过的未选中主机保持空闲")
    }

    private static func testClient() async throws {
        let state = FileManager.default.temporaryDirectory.appendingPathComponent("ka-ssh-fake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: state) }
        let script = state.appendingPathComponent("ssh")
        try fakeSSH.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        setenv("KINGAGENT_FAKE_SSH_STATE", state.path, 1)
        let log = state.appendingPathComponent("log")

        let profile = HostProfile(name: "probe", host: "127.0.0.1", user: "probe", port: 22)
        let client = SSHClient(profile: profile)
        await client.setSSHExecutable(script.path)

        func mode(_ value: String) throws {
            try value.write(to: state.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
        }
        func logged() -> String {
            (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        }
        func exitCount(_ text: String) -> Int {
            text.components(separatedBy: "-O exit").count - 1
        }

        try mode("up")
        try await client.connect()
        let connected = await client.isConnected
        try expect(connected, "假 ssh 应能建立 ControlMaster")
        let afterConnect = exitCount(logged())
        let alive = await client.confirmAlive()
        try expect(alive, "通着的 master 探测应成功")
        let afterProbe = logged()
        try expect(afterProbe.contains("-O check"), "探测应使用 ssh -O check")
        try expect(afterProbe.contains("KA_OK"), "探测应再跑一条廉价命令")
        try expect(exitCount(afterProbe) == afterConnect, "活连接的探测不能 ssh -O exit，否则会拆掉正在跑的会话")

        let session = try await client.makeExecProcess("sleep 30")
        session.standardOutput = FileHandle.nullDevice
        session.standardError = FileHandle.nullDevice
        session.standardInput = FileHandle.nullDevice
        try session.run()
        let stillAlive = await client.confirmAlive()
        try expect(stillAlive && session.isRunning, "探测不能杀掉已经挂在这条 master 上的会话")

        try mode("remote-error")
        do {
            _ = try await client.run("echo hi")
            throw Check("远端普通失败应抛错")
        } catch is Check {
            throw Check("远端普通失败应抛错")
        } catch {
            let stillConnected = await client.isConnected
            try expect(stillConnected, "远端命令失败不能把连接标成断开")
        }
        try mode("up")

        try mode("reset")
        let exitsBeforeDrop = exitCount(logged())
        do {
            _ = try await client.run("echo hi")
            throw Check("传输失败应抛错")
        } catch is Check {
            throw Check("传输失败应抛错")
        } catch {
            let dropped = await client.isConnected
            try expect(!dropped, "传输失败应清掉 isConnected")
            let reason = await client.disconnectReason ?? ""
            try expect(reason.contains("Connection reset"), "断线原因应留住 ssh 的第一行")
        }
        try expect(exitCount(logged()) == exitsBeforeDrop, "标记断线本身不应拆 master")
        try expect(session.isRunning, "只标记断线时，活会话进程还在")
        _ = try await client.run("echo hi")
        let restored = await client.isConnected
        try expect(restored, "下一次命令应在退役死 master 之后重新连上")
        try expect(exitCount(logged()) > exitsBeforeDrop, "重连要先 ssh -O exit 再建立新 master")
        let deadline = Date().addingTimeInterval(2)
        while session.isRunning, Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try expect(!session.isRunning, "确认断线并重连后，旧 master 上的会话应随 -O exit 结束")

        try mode("hang")
        let started = Date()
        let hung = await client.confirmAlive(timeout: 2)
        try expect(!hung, "无响应的 master 应判为断开")
        try expect(Date().timeIntervalSince(started) < 6, "探测超时不应等到假 ssh 自己睡完")

        try mode("refuse")
        do {
            try await client.reestablish()
            throw Check("拒绝连接时应失败")
        } catch is Check {
            throw Check("拒绝连接时应失败")
        } catch {
            let up = await client.isConnected
            try expect(!up, "重连失败后不能仍显示已连接")
        }
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw Check(message) }
    }

    private static let fakeSSH = #"""
    #!/bin/bash
    state="${KINGAGENT_FAKE_SSH_STATE:?}"
    mkdir -p "$state"
    printf '%s\n' "$*" >> "$state/log"
    control=""
    op=""
    prev=""
    for arg in "$@"; do
      case "$prev" in
        -o)
          case "$arg" in
            ControlPath=*) control="${arg#ControlPath=}" ;;
          esac
          ;;
        -O) op="$arg" ;;
      esac
      prev="$arg"
    done
    mode="up"
    if [[ -f "$state/mode" ]]; then
      mode="$(tr -d '[:space:]' < "$state/mode")"
    fi
    if [[ "$op" == "check" ]]; then
      if [[ "$mode" == "no-master" || ! -e "$control" ]]; then
        echo "Control socket connect: No such file or directory" >&2
        exit 255
      fi
      exit 0
    fi
    if [[ "$op" == "exit" ]]; then
      rm -f "$control"
      if [[ -f "$state/children" ]]; then
        while read -r pid; do
          kill "$pid" 2>/dev/null || true
        done < "$state/children"
      fi
      if [[ "$mode" == "reset" ]]; then
        echo up > "$state/mode"
      fi
      exit 0
    fi
    if [[ " $* " == *" -N "* && " $* " == *" -f "* ]]; then
      if [[ "$mode" == "refuse" ]]; then
        echo "ssh: connect to host port 22: Operation timed out" >&2
        exit 255
      fi
      : > "$control"
      exit 0
    fi
    remote="${@: -1}"
    if [[ "$mode" == "reset" ]]; then
      echo "Connection reset by peer" >&2
      exit 255
    fi
    if [[ "$mode" == "hang" ]]; then
      sleep 30
      exit 0
    fi
    if [[ "$mode" == "remote-error" ]]; then
      echo "fatal: not a git repository" >&2
      exit 1
    fi
    case "$remote" in
      *PSVersionTable*) exit 1 ;;
      *UNIX_OK*) printf 'UNIX_OK\n'; exit 0 ;;
      *uname*) printf 'Darwin\n'; exit 0 ;;
      *KA_OK*) printf 'KA_OK'; exit 0 ;;
      *"sleep "*)
        echo $$ >> "$state/children"
        sleep 30
        exit 0
        ;;
    esac
    printf 'ok\n'
    exit 0
    """#
}
