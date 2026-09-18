# Agent.md

KingAgent 是 SwiftUI macOS 桌面应用：用系统 ssh 连接远端主机，在图形界面里驱动远端已安装的编码 Agent CLI（claude / grok / codex），并读写远端模型配置。本仓库**不内嵌 Agent 运行时**，只做托管。

## 构建与运行

```bash
./run    # 等价于 scripts/run.sh，自动指向 Xcode 工具链
```

必须用完整 Xcode 工具链。CommandLineTools 缺 `SwiftUIMacros`，`@State` / `@Observable` 会直接编译失败——裸跑 `swift run` 时看到的报错通常不是根因。手动跑先 `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`。

本仓库没有测试目标，`swift test` 是空的。`scripts/*.py` 是手工探测脚本，需要 `~/.ssh/id_rsa` 和真实可达的主机（`probe_fs_terminal.py`、`verify_powershell_remote.py` 会连 `user@192.168.1.10`）。按需单独跑你要验证的那一个，先确认目标主机可达。

## 代码地图

- `AppModel.swift` — `SessionController`，唯一的 UI 状态中枢（已约 800 行，加东西前先想好该不该放这里）
- `Services/HostStore.swift` — `@MainActor`，主机 / 项目 / 对话三级模型与 JSON 持久化
- `Services/SSHConfigReader.swift` — 解析 `~/.ssh/config`（含 `Include`），供「添加主机」挑主机；导入的主机记录别名并据此直连
- `Models/SidebarModels.swift` — `ProjectItem` / `ConversationItem` / `StoredChatMessage`
- `Views/SidebarView.swift` — 侧边栏三级树 + `HostEditSheet` / `NewConversationSheet`
- `Views/ProjectEditSheet.swift` — 项目弹窗，两种模式（`isAdding`）：**添加项目**＝项目名 + 远端目录浏览器，只建项目不建对话；**编辑项目**＝改名，路径只读不写回。浏览走一个短命 `SSHClient`（`controlPathSuffix` 给它独立 socket，避免 `deinit` 拆掉主机的共享连接）
- `Services/SSHClient.swift` — actor，ControlMaster 多路复用 + `wrap()` 命令拼装
- `Services/AgentBridge.swift` — actor，拉起远端 Agent 进程并解析流式事件
- `Services/RemoteFS.swift` / `ModelConfigService.swift` — 远端文件与模型配置读写
- `Support/ShellQuoting.swift` — 引号、`cd` 前缀、PATH 前缀、ANSI 剥离

## 数据模型

**会话单位是对话（Conversation），不是主机。** 层级为主机 → 项目 → 对话；`SessionController` 的工作区 key 是 `selectedConversationID`，切换对话才保存 / 恢复状态。

**`SSHClient` 按主机共享，不属于对话工作区。** 一个主机一个连接，存在 `hostSSH: [UUID: SSHClient]`；`bridge` / `remoteFS` / `terminal` 才是每对话一份。往工作区里加连接类字段前先确认它该不该按主机共享——放错层级会让同主机的多个对话互相拆掉连接。

**持久化分两个文件**（`~/Library/Application Support/KingAgent/`）：`hosts.json` 存主机，`tree.json` 存项目与对话（含聊天记录）。两者独立读写，`save()` 同时写两份；改存储结构时注意别只动一边。

## 硬性约束

**远端命令一律经 `SSHClient.run` / `makeExecProcess`。** 它们在内部用 `ShellQuoting.wrap` 拼出 `bash -lc` 或 PowerShell 包装；手写拼接会破坏引号转义与 PATH 注入。

**每条远端命令都要覆盖 unix 与 powershell 两个分支。** 远端 shell 在连接时探测一次并缓存在 `shellKind`。unix 分支涉及 JSON 或文件写入时用 `python3 -c`，不要写 shell 内联脚本；powershell 分支注意 `python` / `py` 两个候选（见 `ModelConfigService.runPython`）。**POSIX shell 内建命令（`exec`、`source` 等）在 PowerShell 下不存在**，`AgentBridge.buildLaunchCommand` 对 claude 分支按 `shellKind` 分派就是这个原因。

**新增 `SessionController` 的 `@Published` 字段要同步四处**：属性声明、`ConversationWorkspace` 字段、`captureWorkspace()`、`applyWorkspace()`。漏掉任何一处，切换对话时该状态会静默丢失。（`ssh` 是例外，它由 `hostSSH` 单独管理。）

**写远端配置坚持读-改-写 + 原子替换**（临时文件 + `os.replace`），保留用户已有字段。目标是用户真实在用的 `~/.claude/settings.json`、`~/.grok/config.toml`、`~/.codex/config.toml`。

**grok 的「身份」和「渠道」是两个文件。** OAuth 凭据在 `~/.grok/auth.json`，渠道在 `~/.grok/config.toml`；凭据解析顺序是模型级 `api_key` → `env_key` → … → session token，所以**用渠道时官方登录掉了也照跑**，只有恢复官方渠道后才会暴露。界面按 `valid` / `refreshable` / `login_required` 三态呈现登录态——**access token 过期不等于需要重新登录**，有 `refresh_token` 时 CLI 下次运行会自行续期，催用户去登是错的。判定口径在 `ModelConfigService.loadGrokAuthStatus`，与 `scripts/probe_grok_auth.py` 的 `classify` 必须一致，改一边要改另一边。登录走 `grok login --device-auth`：非 TTY 下可用（不需要 `forceTTY`），但**输出全在 stderr**，而 `SSHClient.run` 会丢掉 stderr，所以必须用 `makeExecProcess` 自己读。登出实现为删 `auth.json`（实测这是凭据的唯一载体），不走 `grok logout`——后者行为未验证且可能挂在交互确认上。写渠道前会把原 `[models].default` 快照到远端 `~/.grok/.kingagent-state.json`，恢复官方渠道时还原（用户在渠道期间自己改过则不覆盖）。

**线程模型：** `SSHClient` / `AgentBridge` 是 actor，`SessionController` / `HostStore` / `TerminalSession` 是 `@MainActor`。跨边界改 UI 状态走 `Task { @MainActor in ... }`。

**Agent 能力不对称：** claude 走持久 `--input-format stream-json`（`--permission-prompt-tool stdio` 才能拿到 `AskUserQuestion`：提问以 `can_use_tool` control_request 到达，应答回 `control_response` 的 `behavior:"allow"` + `updatedInput.answers`）。**claude 不要迁 ACP**：它不原生说 ACP（需社区适配器），且 stream-json 上还挂着逐调用用量、`session_id`/`--resume`、子代理流、TodoWrite；提问通路已实测可用（2026-09，claude 2.1.270，与应用同款参数）。grok 走持久 `grok agent --always-approve --no-leader stdio`（ACP JSON-RPC；`ask_user_question` 是反向请求 `_x.ai/ask_user_question`，答完再回 `{outcome:"accepted", answers:{...}}`）。**不要用 `grok --single` 做主对话**：那是非交互会话，提问工具会立刻失败。`oneShotText` / 发送失败的兜底仍走 `--single`（claude 的兜底里模型不会被提供提问工具，会自行改用文字，行为可接受）。codex 仍走 `runOnce`。`AgentBridge.parseAgentEvents` 按 `AgentKind` 分派，返回 `ParsedAgentLine`（事件 + 只有该行知道的用量数字）；解析不出的行由 `handleStdoutLine` 兜底为纯文本，但 claude 的 `stream_event` 等**协议行标记为 `isProtocol` 后静默丢弃**——开了 `--include-partial-messages` 后每个 token 都是一行，不能被当成噪声刷进聊天区。

**Claude 会话续传：** 界面历史来自 `ConversationItem.messages`，远端上下文则依赖 Claude 自己的 session。`AgentBridge` 从流式事件抓 `session_id`，`SessionController` 写回 `ConversationItem.claudeSessionID`；重启进程时 `buildLaunchCommand` 拼 `--resume <id>`。resume 失败（远端 session 已清理）会清空 ID 并降级为新会话——**界面有历史 ≠ 模型有上下文**，两边是独立的。

**上下文用量以 CLI 上报为准。** claude 的 `--include-partial-messages` 让 `message_start` / `message_delta` 带出每次 API 调用的用量，`AgentBridge` 用其中的 `input + cache_creation + cache_read` 作为当前 prompt 大小（与 Claude Code statusline 同口径），窗口取 `result.modelUsage[].contextWindow`。**不要改用 `result.usage` 求和**：那是整个 turn 的累加，带工具调用的 turn 会按调用次数翻倍。CLI 两次上报之间，`AgentBridge` 按流出的字符数外推，事件里标 `isEstimate: true`，下一次上报即覆盖；`message_start` 的残缺值只暂存、不发布。`/compact` 会清掉基线。**没有这个 flag 就没有用量事件**（print 模式下 statusline 不执行、hook 里也没有），远端 claude 太旧会直接 `unknown option` 启动失败。

**聊天区只显示白名单 system 事件。** `SessionController.handle(_:)` 的 `.system` 分支按关键词过滤（API / 重试 / 就绪 / 失败 …），新加的系统提示不含这些词就不会出现在界面上。

**远端 stderr 是脏的。** PowerShell 会混入 `~~~~` 波浪线、`Line |`、PSReadLine 提示符残片，`AgentBridge.handleStderrLine` 先剥 ANSI 再过滤装饰行，`SessionController.compactError` 把多行错误压成前 3 行。加远端命令时预期拿到噪声，不要直接透传。

## 已知缺口

下面这处看起来能用、实际没有完整实现，改动前先确认是否已被修复：

- `SidebarView.hostSSHAlive` 自身又要求 `selectedHostID == host.id`，导致未选中主机的状态灯恒为灰色，并非真正的「连接存活」提示。

## 安全

远端 Claude 以 `--dangerously-skip-permissions` 启动，SSH 用 `BatchMode=yes`（界面内不提示密码）。调整这些参数前先确认影响面。
