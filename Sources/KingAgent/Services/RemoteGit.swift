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

    /// 一次性把「写提交信息要用的素材」取回来：改动文件清单 + 前若干文件的 diff。
    ///
    /// 这是 `commitProject` 提速的关键——素材由远端 shell 一轮取齐，再交给一次纯补全调用，
    /// 省掉让 Agent 自己跑 `git status`/`git diff` 的多轮工具往返。
    ///
    /// `includeUnstaged` 与提交时的口径一致：真＝相对 HEAD 的全部改动（含未跟踪），
    /// 假＝已暂存的改动。返回 nil 表示远端不是仓库或没有可读改动。
    func changesDigest(at path: String, includeUnstaged: Bool) async -> String? {
        let kind = await ssh.shellKind
        let script = kind == .powershell
            ? Self.psDigestScript(path: path, includeUnstaged: includeUnstaged)
            : Self.unixDigestScript(path: path, includeUnstaged: includeUnstaged)
        guard let raw = try? await ssh.run(script, timeout: 60) else { return nil }
        return Self.sanitizeDigest(raw)
    }

    /// 列本地 + 远端分支。每次打开菜单现读，不缓存——分支可能被 Agent 或别的终端改掉。
    func branches(at path: String) async throws -> [RemoteBranch] {
        let kind = await ssh.shellKind
        let script = kind == .powershell
            ? Self.psBranchesScript(path)
            : Self.unixBranchesScript(path)
        return Self.parseBranches(try await ssh.run(script, timeout: 30))
    }

    /// 切分支，或从当前位置新建并检出。
    ///
    /// 远端分支（`origin/xxx`）走 checkout 的自动跟踪：git 会建同名本地分支；只有当本地
    /// 已有同名分支时才会变成「切到本地那个」，那种情况由调用方在列表里已经消歧（重名不出现）。
    func checkout(at path: String, branch: String, createNew: Bool) async throws {
        let kind = await ssh.shellKind
        let script = kind == .powershell
            ? Self.psCheckoutScript(path: path, branch: branch, createNew: createNew)
            : Self.unixCheckoutScript(path: path, branch: branch, createNew: createNew)
        _ = try await ssh.run(script, timeout: 120)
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

    /// 改动清单 + diff 素材。`--stat` 给整体印象，逐文件 `diff` 限长避免一条巨型改动
    /// 把素材撑爆（模型的补全请求只需要够判断意图的部分）。
    ///
    /// 文件清单取 `--name-status` 而不是 `--porcelain`：语义一眼可读（`M`/`A`/`D`），
    /// 也不必在 Swift 侧再解析状态位。未跟踪文件在「含未暂存」时才算进来（`ls-files -o`）。
    private static func unixDigestScript(path: String, includeUnstaged: Bool) -> String {
        let p = ShellQuoting.quote(path)
        let diffArgs = includeUnstaged ? "HEAD" : "--cached"
        return """
        if ! git -C \(p) rev-parse --is-inside-work-tree >/dev/null 2>&1; then exit 0; fi
        git -C \(p) diff \(diffArgs) --stat 2>/dev/null | head -n 60
        printf '\\n'
        git -C \(p) diff \(diffArgs) --name-status 2>/dev/null | head -n 60
        \(includeUnstaged ? "git -C \(p) ls-files --others --exclude-standard 2>/dev/null | head -n 60 | sed 's/^/?\\t/'\n        " : "")
        printf '\\n'
        git -C \(p) diff \(diffArgs) --no-color -U2 2>/dev/null | head -n 400
        true
        """
    }

    /// `for-each-ref` 而不是 `git branch -a`：后者在 HEAD 分离时把 `(HEAD detached at …)`
    /// 当成一个分支名吐出来，还会附上 `remotes/origin/HEAD -> origin/main` 这种符号行。
    /// 这里同时取出上游与「本地是否有同名远端」，让 Swift 侧不必再发一轮查询。
    private static func unixBranchesScript(_ path: String) -> String {
        let p = ShellQuoting.quote(path)
        return """
        if ! command -v git >/dev/null 2>&1; then printf 'NOGIT'; exit 0; fi
        if ! git -C \(p) rev-parse --is-inside-work-tree >/dev/null 2>&1; then printf 'NOREPO'; exit 0; fi
        printf 'BRANCH\\t%s\\n' "$(git -C \(p) symbolic-ref --short HEAD 2>/dev/null || git -C \(p) rev-parse --short HEAD 2>/dev/null)"
        git -C \(p) for-each-ref --format='L\\t%(refname:short)\\t%(upstream:short)' refs/heads 2>/dev/null
        git -C \(p) for-each-ref --format='R\\t%(refname:short)' refs/remotes 2>/dev/null
        true
        """
    }

    private static func unixCheckoutScript(path: String, branch: String, createNew: Bool) -> String {
        let p = ShellQuoting.quote(path)
        let b = ShellQuoting.quote(branch)
        return createNew
            ? "git -C \(p) checkout -b \(b)"
            : "git -C \(p) checkout \(b)"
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

    /// `unixDigestScript` 的 PowerShell 版，输出分段与取行上限保持一致。
    private static func psDigestScript(path: String, includeUnstaged: Bool) -> String {
        let p = ShellQuoting.psQuote(path)
        let diffArgs = includeUnstaged ? "HEAD" : "--cached"
        let others = includeUnstaged
            ? "git -C $p ls-files --others --exclude-standard 2>$null | Select-Object -First 60 | ForEach-Object { \"?`t$_\" }\n"
            : ""
        return """
        $p = \(p)
        $ok = $false
        try { git -C $p rev-parse --is-inside-work-tree *> $null; if ($LASTEXITCODE -eq 0) { $ok = $true } } catch { }
        if (-not $ok) { exit 0 }
        git -C $p diff \(diffArgs) --stat 2>$null | Select-Object -First 60
        Write-Output ''
        git -C $p diff \(diffArgs) --name-status 2>$null | Select-Object -First 60
        \(others)Write-Output ''
        git -C $p diff \(diffArgs) --no-color -U2 2>$null | Select-Object -First 400
        exit 0
        """
    }

    private static func psBranchesScript(_ path: String) -> String {
        let p = ShellQuoting.psQuote(path)
        return """
        $p = \(p)
        if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Write-Output 'NOGIT'; exit 0 }
        $ok = $false
        try { git -C $p rev-parse --is-inside-work-tree *> $null; if ($LASTEXITCODE -eq 0) { $ok = $true } } catch { }
        if (-not $ok) { Write-Output 'NOREPO'; exit 0 }
        $b = git -C $p symbolic-ref --short HEAD 2>$null
        if (-not $b) { $b = git -C $p rev-parse --short HEAD 2>$null }
        Write-Output ("BRANCH`t" + $b)
        git -C $p for-each-ref "--format=L`t%(refname:short)`t%(upstream:short)" refs/heads 2>$null
        git -C $p for-each-ref "--format=R`t%(refname:short)" refs/remotes 2>$null
        exit 0
        """
    }

    private static func psCheckoutScript(path: String, branch: String, createNew: Bool) -> String {
        let p = ShellQuoting.psQuote(path)
        let b = ShellQuoting.psQuote(branch)
        let flag = createNew ? "-b " : ""
        return "git -C \(p) checkout \(flag)\(b); if ($LASTEXITCODE -ne 0) { exit 1 }"
    }

    // MARK: - 解析

    /// 素材清洗：丢掉空行与 ANSI，整体限长。脚本那边已经限了行数，这里再兜一层字节上限——
    /// 远端输出偶尔会带上登录 shell 的横幅，限长能让它进不了补全请求。
    static func sanitizeDigest(_ raw: String) -> String? {
        let cleaned = ANSI.strip(raw)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(12_000))
    }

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
            case "worktree":
                status.hasUnstagedChanges = true
                status.unstagedAdditions += Int(parts[0]) ?? 0
                status.unstagedDeletions += Int(parts[1]) ?? 0
            case "total":
                status.additions += Int(parts[0]) ?? 0
                status.deletions += Int(parts[1]) ?? 0
            default:
                break
            }
        }

        // 只有分隔行没有内容 = 仓库为空；仍当作有效状态，界面显示 0 改动。
        return .ready(status)
    }

    /// 解析分支列表。`NOGIT` / `NOREPO` 已经在 `status(at:)` 里判过，这里只做防御。
    static func parseBranches(_ raw: String) -> [RemoteBranch] {
        var current = ""
        var locals: [RemoteBranch] = []
        var remotes: [RemoteBranch] = []

        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }

            let parts = trimmed.components(separatedBy: "\t")
            switch parts.first {
            case "BRANCH":
                current = parts.count > 1 ? parts[1] : ""
            case "L":
                guard parts.count > 1, !parts[1].isEmpty else { continue }
                let upstream = parts.count > 2 ? parts[2] : ""
                locals.append(RemoteBranch(name: parts[1], isRemote: false, upstream: upstream))
            case "R":
                guard parts.count > 1, !parts[1].isEmpty else { continue }
                // `refs/remotes` 下每条远端分支都有一条 `origin/HEAD` 符号引用，它不是可切换的分支。
                guard !parts[1].hasSuffix("/HEAD") else { continue }
                remotes.append(RemoteBranch(name: parts[1], isRemote: true, upstream: ""))
            default:
                continue
            }
        }

        for index in locals.indices where locals[index].name == current && !current.isEmpty {
            locals[index].isCurrent = true
        }

        // 本地已有同名分支时不再列出对应的远端分支：两者显示同一个名字，用户分辨不出
        // 点哪个会切到本地那个（`git checkout <name>` 优先本地）。
        let localNames = Set(locals.map(\.name))
        let visibleRemotes = remotes.filter { !localNames.contains($0.shortName) }

        return locals + visibleRemotes
    }
}
