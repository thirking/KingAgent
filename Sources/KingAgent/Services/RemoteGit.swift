import Foundation

/// 远端项目目录的 git 读写。
///
/// 两条分支都输出同一种制表符分隔的文本行，由 Swift 一侧解析——不在远端拼 JSON，
/// 省掉 `python3` 这一层依赖（远端未必有 python3，但 git 的 numstat 是纯文本）。
/// 所有命令用 `git -C <dir>` 而不是先 `cd`，这样路径里带空格或 `~` 都不需要额外处理。
struct RemoteGit {
    let ssh: SSHClient

    // MARK: - 读

    func status(at path: String) async -> RemoteGitState {
        let kind = await ssh.shellKind
        let script = kind == .powershell ? Self.psStatusScript(path) : Self.unixStatusScript(path)
        do {
            let raw = try await ssh.run(script, timeout: 30)
            return Self.parseStatus(raw, workingDirectory: path)
        } catch {
            return .unavailable(error.localizedDescription)
        }
    }

    // MARK: - 写

    /// `includeUnstaged` 为真时先 `git add -A`；为假只提交已暂存的内容。
    /// 返回 git 自己那条提交摘要（`[main abc123] …`），由调用方决定怎么展示。
    func commit(at path: String, message: String, includeUnstaged: Bool) async throws -> String {
        let kind = await ssh.shellKind
        let script = kind == .powershell
            ? Self.psCommitScript(path: path, message: message, includeUnstaged: includeUnstaged)
            : Self.unixCommitScript(path: path, message: message, includeUnstaged: includeUnstaged)
        return try await ssh.run(script, timeout: 120)
    }

    func push(at path: String) async throws {
        let kind = await ssh.shellKind
        let script = kind == .powershell
            ? Self.psPushScript(path)
            : Self.unixPushScript(path)
        // 成功时 git push 把进度写 stderr，stdout 基本是空的；这里只要它不抛。
        _ = try await ssh.run(script, timeout: 180)
    }

    // MARK: - 脚本（unix）

    private static func unixStatusScript(_ path: String) -> String {
        let p = ShellQuoting.quote(path)
        return """
        P=\(p)
        if ! command -v git >/dev/null 2>&1; then printf 'NOGIT'; exit 0; fi
        if ! git -C "$P" rev-parse --is-inside-work-tree >/dev/null 2>&1; then printf 'NOREPO'; exit 0; fi
        # 未出生的分支（仓库还没有第一个提交）下 rev-parse 只回一个 "HEAD"，symbolic-ref 才给得出真实分支名。
        printf 'BRANCH\\t%s\\n' "$(git -C "$P" symbolic-ref --short HEAD 2>/dev/null || git -C "$P" rev-parse --abbrev-ref HEAD 2>/dev/null)"
        RN=$(git -C "$P" remote 2>/dev/null | head -n 1)
        printf 'REMOTE\\t%s\\n' "$RN"
        printf 'REMOTEURL\\t%s\\n' "$(git -C "$P" remote get-url "$RN" 2>/dev/null)"
        if git -C "$P" rev-parse --verify '@{u}' >/dev/null 2>&1; then
          printf 'UPSTREAM\\t%s\\n' "$(git -C "$P" rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null)"
          printf 'AHEAD\\t%s\\n' "$(git -C "$P" rev-list --count '@{u}..HEAD' 2>/dev/null)"
        fi
        printf -- '---CACHED\\n'
        git -C "$P" diff --cached --numstat 2>/dev/null
        printf -- '---WORKTREE\\n'
        git -C "$P" diff --numstat 2>/dev/null
        printf -- '---TOTAL\\n'
        if git -C "$P" rev-parse --verify HEAD >/dev/null 2>&1; then
          git -C "$P" diff HEAD --numstat 2>/dev/null
        else
          git -C "$P" diff --cached --numstat 2>/dev/null
        fi
        true
        """
    }

    private static func unixCommitScript(path: String, message: String, includeUnstaged: Bool) -> String {
        let p = ShellQuoting.quote(path)
        let add = includeUnstaged ? "git -C \(p) add -A && " : ""
        return add + "git -C \(p) commit -m \(ShellQuoting.quote(message))"
    }

    private static func unixPushScript(_ path: String) -> String {
        "git -C \(ShellQuoting.quote(path)) push"
    }

    // MARK: - 脚本（powershell）

    private static func psStatusScript(_ path: String) -> String {
        let p = ShellQuoting.psQuote(path)
        return """
        $p = \(p)
        if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Write-Output 'NOGIT'; exit 0 }
        $ok = $false
        try { git -C $p rev-parse --is-inside-work-tree *> $null; if ($LASTEXITCODE -eq 0) { $ok = $true } } catch { }
        if (-not $ok) { Write-Output 'NOREPO'; exit 0 }
        $b = git -C $p symbolic-ref --short HEAD 2>$null
        if (-not $b) { $b = git -C $p rev-parse --abbrev-ref HEAD 2>$null }
        Write-Output ("BRANCH`t" + $b)
        $rn = @(git -C $p remote 2>$null) | Select-Object -First 1
        Write-Output ("REMOTE`t" + $rn)
        if ($null -ne $rn -and "$rn" -ne '') {
          Write-Output ("REMOTEURL`t" + (git -C $p remote get-url "$rn" 2>$null))
        } else {
          Write-Output "REMOTEURL`t"
        }
        $hasHead = $false
        git -C $p rev-parse --verify HEAD *> $null
        if ($LASTEXITCODE -eq 0) { $hasHead = $true }
        git -C $p rev-parse --verify '@{u}' *> $null
        if ($LASTEXITCODE -eq 0) {
          Write-Output ("UPSTREAM`t" + (git -C $p rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>$null))
          Write-Output ("AHEAD`t" + (git -C $p rev-list --count '@{u}..HEAD' 2>$null))
        }
        Write-Output '---CACHED'
        git -C $p diff --cached --numstat 2>$null
        Write-Output '---WORKTREE'
        git -C $p diff --numstat 2>$null
        Write-Output '---TOTAL'
        if ($hasHead) { git -C $p diff HEAD --numstat 2>$null } else { git -C $p diff --cached --numstat 2>$null }
        exit 0
        """
    }

    private static func psCommitScript(path: String, message: String, includeUnstaged: Bool) -> String {
        let p = ShellQuoting.psQuote(path)
        let add = includeUnstaged
            ? "git -C \(p) add -A; if ($LASTEXITCODE -ne 0) { exit 1 }; "
            : ""
        return add + "git -C \(p) commit -m \(ShellQuoting.psQuote(message)); if ($LASTEXITCODE -ne 0) { exit 1 }"
    }

    private static func psPushScript(_ path: String) -> String {
        let p = ShellQuoting.psQuote(path)
        return "git -C \(p) push; if ($LASTEXITCODE -ne 0) { exit 1 }"
    }

    // MARK: - 解析

    static func parseStatus(_ raw: String, workingDirectory: String) -> RemoteGitState {
        let lines = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        if lines.contains("NOGIT") { return .unavailable("远端未安装 git") }
        if lines.contains("NOREPO") { return .unavailable("非 git 仓库") }

        var status = RemoteGitStatus()
        status.workingDirectory = workingDirectory
        var section = ""

        for line in lines {
            switch line {
            case "---CACHED": section = "cached"; continue
            case "---WORKTREE": section = "worktree"; continue
            case "---TOTAL": section = "total"; continue
            default: break
            }

            if section.isEmpty {
                let parts = line.components(separatedBy: "\t")
                guard parts.count >= 2 else { continue }
                switch parts[0] {
                case "BRANCH": status.branch = parts[1]
                case "REMOTE": status.remoteName = parts[1]
                case "REMOTEURL": status.remoteURL = parts[1]
                case "UPSTREAM": status.upstream = parts[1]
                case "AHEAD": status.ahead = Int(parts[1]) ?? 0
                default: break
                }
                continue
            }

            // numstat 行：`新增\t删除\t路径`，二进制文件的两列是 `-`。
            let parts = line.components(separatedBy: "\t")
            guard parts.count >= 3 else { continue }
            switch section {
            case "cached":
                status.hasStagedChanges = true
                status.stagedFiles += 1
            case "worktree":
                status.hasUnstagedChanges = true
                status.unstagedAdditions += Int(parts[0]) ?? 0
                status.unstagedDeletions += Int(parts[1]) ?? 0
            case "total":
                status.additions += Int(parts[0]) ?? 0
                status.deletions += Int(parts[1]) ?? 0
                status.changedFiles += 1
            default:
                break
            }
        }

        // 只有分隔行没有内容 = 仓库为空；仍当作有效状态，界面显示 0 改动。
        return .ready(status)
    }
}
