import Foundation

/// 远端项目目录的工作区状态，读自 git。
struct RemoteGitStatus: Equatable, Sendable {
    var branch: String = ""
    var remoteName: String = ""
    var remoteURL: String = ""
    var workingDirectory: String = ""
    /// 已暂存 + 未暂存的**跟踪文件**改动合计（`git diff HEAD --numstat` 求和）。
    /// 不含未跟踪文件：新建但还没 `git add` 的文件不进这里，否则一个临时脚本也会把数字顶上去。
    var additions: Int = 0
    var deletions: Int = 0
    /// 仅未暂存部分的改动量，显示在「包含未暂存的更改」开关右侧。
    var unstagedAdditions: Int = 0
    var unstagedDeletions: Int = 0
    /// 上游分支（`origin/main`）；空表示这个分支还没有上游。
    var upstream: String = ""
    /// 领先上游的提交数，决定「推送」是否可点。
    var ahead: Int = 0
    var hasStagedChanges: Bool = false
    var hasUnstagedChanges: Bool = false

    var changeSummary: String { "+\(additions) -\(deletions)" }

    var unstagedSummary: String { "+\(unstagedAdditions) -\(unstagedDeletions)" }

    /// 有上游且确实领先，推才推得动；没上游时 git push 只会以 fatal 结尾。
    var canPush: Bool { !upstream.isEmpty && ahead > 0 }

    /// 已暂存（或按开关含未暂存）里有没有东西可提交——两个都没有时 `git commit` 必然失败。
    func hasSomethingToCommit(includeUnstaged: Bool) -> Bool {
        includeUnstaged ? (hasStagedChanges || hasUnstagedChanges) : hasStagedChanges
    }
}

/// 环境信息的一次读取结果。加载中与「读不到」要分开：前者不该渲染成失败。
enum RemoteGitState: Equatable, Sendable {
    case loading
    /// 非 git 仓库、远端没有 git，或命令失败。
    case unavailable(String)
    case ready(RemoteGitStatus)
}

/// 分支菜单里的一条。本地分支与远端追踪分支共用一个类型，靠 `isRemote` 区分。
struct RemoteBranch: Identifiable, Equatable, Sendable {
    /// 本地分支是短名（`master`），远端分支带远端前缀（`origin/feature/x`）。
    var name: String
    var isRemote: Bool
    /// 本地分支的上游短名（`origin/main`）；空表示没有上游。
    var upstream: String = ""
    var isCurrent: Bool = false

    var id: String { name }

    /// 远端分支去掉 `origin/` 之后的名字，也就是检出时会创建的本地分支名。
    var shortName: String {
        guard isRemote, let slash = name.firstIndex(of: "/") else { return name }
        return String(name[name.index(after: slash)...])
    }
}

enum TodoStatus: String, Sendable {
    case pending
    case inProgress = "in_progress"
    case completed
}

/// Claude `TodoWrite` 的一行。整份列表每次全量下发，所以后一次直接替换前一次。
struct TodoItem: Equatable, Sendable {
    var content: String
    var status: TodoStatus
}
