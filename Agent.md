# Agent.md

KingAgent 是 SwiftUI macOS 桌面应用：用系统 ssh 连接远端主机，在图形界面里驱动远端已安装的编码 Agent CLI（claude / grok / codex）。聊天模型和思考强度按对话选择，由远端 Agent CLI 解析。

## 构建与运行

```bash
./run    # 等价于 scripts/run.sh，自动指向 Xcode 工具链
```

必须用完整 Xcode 工具链。CommandLineTools 缺 `SwiftUIMacros`，`@State` / `@Observable` 会直接编译失败——裸跑 `swift run` 时看到的报错通常不是根因。手动跑先 `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`。

本仓库没有 SwiftPM 测试目标，`swift test` 不含用例；离线自动化验证由本地脚本承担（`scripts/verify_agent_stop.py`、`verify_ssh_liveness.py`、`verify_migration.py`、`verify_transcript_bench.py`、`verify_fork.py`、`verify_sidebar_order.py`、`verify_update_url_plan.sh` 等，不依赖远端主机）。`e2e_*.py`、`probe_*.py`、`verify_powershell_remote.py` 是手工探测脚本，需要 `~/.ssh/id_rsa` 和真实可达的主机；连 Windows 的脚本（`e2e_fs.py`、`probe_fs_terminal.py`、`verify_powershell_remote.py`）读取环境变量 `KA_WINDOWS_SSH_HOST`（形如 `user@host`），没设置时前两个跳过 Windows，最后一个直接退出。按需单独跑你要验证的那一个，先确认目标主机可达。

## 代码地图

- `AppModel.swift` — `SessionController`，唯一的 UI 状态中枢（已超 3000 行，加东西前先想好该不该放这里）
- `Services/HostStore.swift` — `@MainActor`，主机 / 项目 / 对话三级模型与 JSON 持久化
- `Services/SSHConfigReader.swift` — 解析 `~/.ssh/config`（含 `Include`），供「添加主机」挑主机；导入的主机记录别名并据此直连
- `Models/SidebarModels.swift` — `ProjectItem` / `ConversationItem` / `StoredChatMessage`
- `Views/SidebarView.swift` — 侧边栏三级树 + `HostEditSheet` / `NewConversationSheet`
- `Views/ProjectEditSheet.swift` — 项目弹窗，两种模式（`isAdding`）：**添加项目**＝项目名 + 远端目录浏览器，只建项目不建对话；**编辑项目**＝改名，路径只读不写回。浏览走一个短命 `SSHClient`（`controlPathSuffix` 给它独立 socket，避免 `deinit` 拆掉主机的共享连接）
- `Views/AskQuestionPanel.swift` — Agent 提问卡片（`AskQuestionPanel`）与工具审批卡片（`ToolApprovalPanel`）
- `Services/SSHClient.swift` — actor，ControlMaster 多路复用 + `wrap()` 命令拼装
- `Services/AgentBridge.swift` — actor，拉起远端 Agent 进程并解析流式事件
- `Services/RemoteFS.swift` — 远端文件读写
- `Services/AgentModelCatalog.swift` — 读取远端 Agent 的模型目录和思考档位
- `Support/ShellQuoting.swift` — 引号、`cd` 前缀、PATH 前缀、ANSI 剥离

## 数据模型

**会话单位是对话（Conversation），不是主机。** 层级为主机 → 项目 → 对话；`SessionController` 的工作区 key 是 `selectedConversationID`，切换对话才保存 / 恢复状态。

**`SSHClient` 按主机共享，不属于对话工作区。** 一个主机一个连接，存在 `hostSSH: [UUID: SSHClient]`；`bridge` / `remoteFS` / `terminals` 才是每对话一份。往工作区里加连接类字段前先确认它该不该按主机共享——放错层级会让同主机的多个对话互相拆掉连接。

**持久化**在 `~/Library/Application Support/KingAgent/`。`hosts.json` 只存主机。`tree.json` 只存项目和对话元数据（标题、模型、session id），**不含消息正文**。每段对话的消息、子代理和摘要在 `transcripts/<uuid>.json`。`HostStore.save()` 把脏对话和两份元数据一起排进串行队列，主线程只做快照；写入是临时文件加原子替换，并在 `backups/` 里轮转。旧的「正文嵌在 tree.json」会在启动时拆出去，原文留在 `backups/premigration/`。失败时 `saveError` 给界面，不要再用 `try?` 把错误吃掉。

## 硬性约束

**远端命令一律经 `SSHClient.run` / `makeExecProcess`。** 它们在内部用 `ShellQuoting.wrap` 拼出 `bash -lc` 或 PowerShell 包装；手写拼接会破坏引号转义与 PATH 注入。

**每条远端命令都要覆盖 unix 与 powershell 两个分支。** 远端 shell 在连接时探测一次并缓存在 `shellKind`。unix 分支涉及 JSON 或文件写入时用 `python3 -c`，不要写 shell 内联脚本；powershell 分支注意 `python` / `py` 两个候选（见 `RemoteAgentProcess.pythonCommand`）。**POSIX shell 内建命令（`exec`、`source` 等）在 PowerShell 下不存在**，`AgentBridge.buildLaunchCommand` 对 claude 分支按 `shellKind` 分派就是这个原因。

**新增 `SessionController` 的 `@Published` 字段要同步四处**：属性声明、`ConversationWorkspace` 字段、`captureWorkspace()`、`applyWorkspace()`。漏掉任何一处，切换对话时该状态会静默丢失。（`ssh` 是例外，它由 `hostSSH` 单独管理。）

**模型和思考强度按对话保存。** `ConversationItem` 保存选择，换模型时清除思考档位。Codex 和 Grok Build 使用各自的 CLI 目录，Claude Code 优先通过原生 `stream-json` `initialize` 控制握手探测模型目录，探测失败或结果为空时降级为官方别名与已有网关缓存。Claude Code 和 Grok Build 切换后恢复会话，Grok 通过 ACP 同步模型 ID，Codex 将模型传给 app-server 的 `thread/start`，思考强度由启动参数设置。Magpie 可用于配置远端 CLI，KingAgent 列出和启动模型均无需 Magpie。

**线程模型：** `SSHClient` / `AgentBridge` 是 actor，`SessionController` / `HostStore` / `TerminalSession` 是 `@MainActor`。跨边界改 UI 状态走 `Task { @MainActor in ... }`。

**Agent 能力不对称与三档权限：** 权限档位 `AgentPermissionMode` 按对话保存在 `ConversationItem.permissionMode`（缺省为 `fullAccess` 完全访问，另有 `supervised` 监督与 `autoAcceptEdits` 自动接受编辑），需要人工确认的审批和提问依次进入 `SessionController.pendingPrompts`，由 `ToolApprovalPanel` / `AskQuestionPanel` 展示。
- **Claude Code** 走持久 `--input-format stream-json`（`--permission-prompt-tool stdio` 同时承载 `AskUserQuestion` 提问与 `can_use_tool` 工具审批，应答回 `control_response` 的 `behavior:"allow"` + `updatedInput`）。权限参数按档位映射：`supervised` → `--permission-mode default`、`autoAcceptEdits` → `--permission-mode acceptEdits`、`fullAccess` → `--dangerously-skip-permissions`。**claude 不要迁 ACP**：它不原生说 ACP（需社区适配器），且 stream-json 上还挂着逐调用用量、`session_id`/`--resume`、子代理流、TodoWrite 与文件回退。
- **Grok Build** 走持久 `grok --no-auto-update [权限参数] agent [--always-approve] --no-leader stdio`（ACP JSON-RPC；`fullAccess` 带 `--always-approve` 且握手 `_meta.yoloMode = true`，其余档位带 `--permission-mode default` / `acceptEdits`，经 `session/request_permission` 与 `_x.ai/ask_user_question` 交互）。**不要用 `grok --single` 做主对话**：那是非交互会话，提问和审批都会失败。Claude / Grok 流式发送失败时的单次调用兜底仅在 `fullAccess` 下启用（较紧档位需要双向审批，不降级）。
- **Codex** 通过 `AgentBridge.runOnce` 按回合启动 `codex app-server --listen stdio://`（JSON-RPC，依次握手 `initialize` / `initialized` / `thread/start` / `turn/start`），启动参数固定包含 `-c approvals_reviewer=user` 与 `-c features.default_mode_request_user_input=true`，三档权限同步映射到启动参数和 `turn/start` 的 `sandboxPolicy`：`supervised`（`untrusted` + `read-only`）、`autoAcceptEdits`（`on-request` + `workspace-write` 且允许网络，自动放行 `item/fileChange/requestApproval`）、`fullAccess`（`never` + `danger-full-access`）。服务端反向请求 `item/tool/requestUserInput` 接入 `AskQuestionPanel`（按问题 `id` 回传 `answers`，支持 `isOther` 自定义输入、`isSecret` 密文输入，非阻塞提问保持 stdio 打开直至答复或跳过），命令/文件/追加权限/MCP 审批走 `ToolApprovalPanel`。
- `AgentBridge.parseAgentEvents` 按 `AgentKind` 分派，返回 `ParsedAgentLine`（事件 + 只有该行知道的用量数字）；解析不出的行由 `handleStdoutLine` 兜底为纯文本，但 claude 的 `stream_event` 等**协议行标记为 `isProtocol` 后静默丢弃**——开了 `--include-partial-messages` 后每个 token 都是一行，不能被当成噪声刷进聊天区。

**Claude 会话续传：** 界面历史来自 `ConversationItem.messages`，远端上下文则依赖 Claude 自己的 session。`AgentBridge` 从流式事件抓 `session_id`，`SessionController` 写回 `ConversationItem.claudeSessionID`；重启进程时 `buildLaunchCommand` 拼 `--resume <id>`。resume 失败（远端 session 已清理）会清空 ID 并降级为新会话——**界面有历史 ≠ 模型有上下文**，两边是独立的。

**上下文用量以 CLI 上报为准。** claude 的 `--include-partial-messages` 让 `message_start` / `message_delta` 带出每次 API 调用的用量，`AgentBridge` 用其中的 `input + cache_creation + cache_read` 作为当前 prompt 大小（与 Claude Code statusline 同口径），窗口取 `result.modelUsage[].contextWindow`。**不要改用 `result.usage` 求和**：那是整个 turn 的累加，带工具调用的 turn 会按调用次数翻倍。CLI 两次上报之间，`AgentBridge` 按流出的字符数外推，事件里标 `isEstimate: true`，下一次上报即覆盖；`message_start` 的残缺值只暂存、不发布。`/compact` 会清掉基线。**没有这个 flag 就没有用量事件**（print 模式下 statusline 不执行、hook 里也没有），远端 claude 太旧会直接 `unknown option` 启动失败。

**聊天区只显示白名单 system 事件。** `SessionController.handle(_:)` 的 `.system` 分支按关键词过滤（API / 重试 / 就绪 / 失败 …），新加的系统提示不含这些词就不会出现在界面上。

**远端 stderr 是脏的。** PowerShell 会混入 `~~~~` 波浪线、`Line |`、PSReadLine 提示符残片，`AgentBridge.handleStderrLine` 先剥 ANSI 再过滤装饰行，`SessionController.compactError` 把多行错误压成前 3 行。加远端命令时预期拿到噪声，不要直接透传。

## 安全

各 Agent 的默认权限档位均为 `fullAccess`（Claude 使用 `--dangerously-skip-permissions`，Grok 使用 `--always-approve`，Codex 使用 `approval_policy=never` 与 `sandbox_mode="danger-full-access"`），收紧权限需在对话内切换为 `supervised` 或 `autoAcceptEdits`。SSH 统一使用 `BatchMode=yes`（界面内不提示密码）。调整这些参数前先确认影响面。
