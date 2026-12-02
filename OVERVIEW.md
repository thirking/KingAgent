# KingAgent 代码总览

> 读者对象：第一次接触这个仓库的工程师。目标：15 分钟内明白它做什么、代码怎么分层、改代码时哪里会踩坑。

---

## 1. 项目定位

KingAgent 使用 SwiftUI 和系统 `ssh` 托管远端 Linux、macOS 或 Windows 上的 Claude Code、Grok Build 和 Codex。聊天区按对话选择各 CLI 的模型和思考强度。

**给谁用**：手上有远程开发机（或一台 Windows 机器跑编码 Agent）的人。工作流：添加主机（可从 `~/.ssh/config` 直接挑）→ 主机下建项目（远程目录）→ 项目下建对话并选定 Agent → 聊天区发任务、看流式回复与工具调用 → 使用内置终端和子代理面板。

**关键设计选择**：不内嵌 Agent 运行时，推理全发生在远端官方 CLI 里。这决定了整个架构是一层**进程托管 + 事件流解析**，而不是 Agent 循环。

---

## 2. 核心特性（按界面清点）

### 侧边栏（主机 → 项目 → 对话）

- 行**扁平化**渲染（`SidebarView.visibleRows`），只有对话行可选中，主机/项目行只负责展开折叠；展开状态存在 `HostStore.expandedHostIDs` / `expandedProjectIDs`。底部是「添加主机」。
- 主机行尾部：默认状态圆点，悬停变 `⋯` 菜单（`SidebarStatusOrMenu`）——新建对话 / 添加项目 / 编辑主机 / 删除主机；状态灯取 `SessionController.connectionStatus(hostID:)`。
- 项目行悬停出现 `+`（在该项目下新建对话）和 `⋯`（编辑项目 / 删除项目），编辑走 `ProjectEditSheet`（改名，路径只读）；对话行是 `AgentKindIcon`（品牌图标，缺失回退 SF Symbol）+ 标题 + 运行中转圈（`busyConversationIDs`），右键可重命名 / 删除。

### 添加 / 编辑主机（`HostEditSheet`）

- **添加时先出 SSH config 选择器**：`SSHConfigReader.loadEntries()` 解析 `~/.ssh/config`（处理 `Include`、通配符、`Match`、`!` 排除），已导入的别名标「已添加」并禁用。
- 导入的主机记下 `HostProfile.sshConfigAlias`，之后 `ssh` 直接用**别名**连接——这是让 `ProxyCommand` / `Match` / `Include` 生效的唯一办法；此时代理地址字段只读，可点「改用手填参数」清掉别名。也支持完全手填 host / user / port / identityFile / 默认项目路径 / 备注。

### 聊天区（`ChatView`，1363 行，全项目最大视图）

- **Agent 回合聚合**：连续的 assistant / tool / 子代理卡片消息合并进一个 `AgentTurnBubble`，工具调用留在同一进程块里。
- **Markdown**（`MarkdownBody`）：消息按块分成若干**片段**——连续的非代码块合成一个正文片段，渲染进**一个 `NSTextView`**（TextKit 1），所以段落之间、段落与表格之间的选择与 ⌘C 走 AppKit 原生路径；代码块是独立 SwiftUI 视图（`MarkdownCodeBlock`，圆角面板 + 横向滚动，长行不折行），代价是它把正文切开、**跨代码块的选择不再连续**（这是「横向滚动」与「整条跨块选择」的取舍）。支持标题、代码围栏（`</>` + 语言名 + 复制按钮的卡片，圆角 12，横向滚动、长行不折行，带基础语法高亮：注释 / 字符串 / 数字 / 关键字，认不出的语言不高亮）、列表、**表格**（`NSTextTable` + 列对齐，无底色、只在行间画细线，首列对齐正文左边缘）、行内样式（加粗 / 斜体 / 链接，行内代码带圆角底色块 —— 由 `MarkdownLayoutManager` 自绘，并用 `kern` 让相邻文字让开：底色块不占排版空间）。`tint` 参数替代了调用点的 `.foregroundStyle`。
- **工具卡**（`ToolBatchCard`）：默认折叠，标题形如「读取 3 个文件，运行 2 个命令」；展开后每个调用一行（`ToolListRow`），优先显示模型写的 `description`，否则按 `command` / `file_path` / `pattern` 等参数推断「读取 xxx」；再展开是输入/输出两块（`ToolDetailBlock`，限高 200 / 280）。**上下文用量环**（`ContextUsageRing`）悬停弹 popover，估算值画虚线且更淡，CLI 上报值实线。
- **图片**：⌘V 粘贴截图 / 剪贴板取图 / `NSOpenPanel` 选图 → `AttachedImage` 缩略图条 → scp 到远端临时目录，路径写进 prompt 让 Agent 自己 Read；claude 同时走原生 vision block。
- **斜杠命令菜单**：输入 `/` 弹出，↑↓ 选择、Return 确认；优先用远端 `system/init` 上报的 `slash_commands`，本地 `SlashCommands.all` 兜底摘要文案。远端列表随对话工作区保存和恢复；后台初始化事件只更新来源对话，不跨应用重启持久化。
- **思考中气泡** `liveThinking`（只流式期间显示，截 6 行）、**停止按钮**（`stopAgent()`，变红色停止键）；**滚动跟随**用 `ChatScrollFollow`（**非 @State 的普通类**，避免每 tick 重渲染）+ 底部 `"chat-bottom"` 哨兵，只有用户往上拖才解除跟随。

### 模型目录

Codex 读取 `codex debug models` 的 JSON 模型目录和档位，Grok Build 解析 `grok models` 的文本目录。Claude Code 提供官方别名，并合并 `$CLAUDE_CONFIG_DIR/cache/gateway-models.json`（默认配置目录是 `~/.claude`）。模型 ID 可手动输入，选择以 `modelID` 和 `thinkingEffort` 保存在对话中，无法迁移的旧选择会提示重新选择。

Claude Code 和 Grok Build 切换时重启进程并恢复会话，Grok 的 ACP 切换沿用 CLI 模型 ID。Codex 将模型传给 app-server 的 `thread/start`，思考强度由启动参数设置。Magpie 可用于配置远端 CLI，KingAgent 列出和启动模型均无需 Magpie。Git 提交信息由用户填写。

### 终端（`TerminalView`，顶栏 `terminal` 按钮在详情区底部展开 300pt）

- **真终端模拟器**（SwiftTerm），多标签：`terminals: [TerminalSession]` + `activeTerminalID`，可新建 / 关闭。
- 每标签一个 `TerminalSession`（`openpty` + `posix_spawn` `ssh -tt`），复用 ControlMaster socket 免二次认证。项目目录用 `ShellQuoting.interactiveShellCommand` 作为 ssh 的远端命令：先 `cd` / `Set-Location`，再 `exec` 成交互登录 shell（PowerShell 用 `EnterNestedPrompt`），**不把 cd 打进 PTY**。清屏去掉 Last login，打开时第一眼就是项目目录里的提示符。
- `TerminalEmulatorStore` 按 session UUID 缓存模拟器视图，切标签不丢屏；`TerminalSession` 留 512KB backlog 供首次显示回放。

### 子代理面板（`SubagentView.swift`，**本轮新增**）

- **要解决的问题**：Claude Code 的 `Task` 工具会派生子代理，子代理自己的文本 / 思考 / 工具调用混在主流里，会把父回合的聊天区冲烂。
- **做法**：claude 启动时带 `--forward-subagent-text`，子代理产生的每条消息都带 `parent_tool_use_id` 出现在流里；父回合里**只留一张胶囊卡片**（`SubagentCardView`），点开右侧 inspector（`SubagentPanelView`）；子代理的全部输出路由进 `SubagentRun.messages`（独立 transcript）。
- 面板两态：**列表**（有多个子代理时标题栏出返回箭头）与**详情**（初始 prompt + transcript + 耗时）。`SubagentStatus` 为 `running` / `done` / `failed`，卡片与列表行同步翻转。持久化：卡片存 `StoredChatMessage.subagent`，transcript 存 `ConversationItem.subagents`。

### 远程文件（`FilesView`）

从顶栏文件夹按钮打开「远程文件」弹窗，复用目录浏览与编辑器；点「完成」或按 Esc 关闭，聊天视图保持挂载。

---

## 3. 整体架构

```
  KingAgentApp (@main)  设 .regular 激活策略；AppResources 的 AppIcon 作运行时图标
        │
  ContentView ──┬─ SidebarView / HostEditSheet / NewConversationSheet / RenameConversationSheet
        │       │  / ProjectEditSheet（添加项目 / 编辑项目）
        │       ├─ ChatView（含 SubagentCardView）+ 右侧 .inspector（SubagentPanelView）
        │       └─ TerminalView ──► SwiftTerm
        ▼
  AppRoot.shared   store: HostStore / session: SessionController（均 @MainActor）
        ├─ workspaces: [UUID: ConversationWorkspace]   ← 每对话一份工作区快照
        ├─ hostSSH:    [UUID: SSHClient]               ← 每主机一份连接
        ▼ 服务层
  ┌─────────────────────────┬─────────────────────┬──────────────────┐
  │ SSHClient (actor)       │ AgentBridge (actor) │ RemoteFS         │
  │ 系统 ssh + ControlMaster│ 远端 Agent 子进程    │ 目录列表 / 读写   │
  │ shellKind 探测           │ 流式事件解析         │ 走 SSHClient.run │
  ├─────────────────────────┼─────────────────────┼──────────────────┤
  │ AgentModelCatalog       │ SSHConfigReader     │ TerminalSession  │
  │ 读取 Agent 原生模型目录   │ 解析 ~/.ssh/config  │ @MainActor，PTY  │
  └─────────────────────────┴─────────────────────┴──────────────────┘
        ▼ 系统 /usr/bin/ssh -o ControlMaster=auto …   ▼ 远端 claude/grok/codex/bash + python3
```

**依赖方向单向**：视图 → `SessionController` → 服务层 → 系统 ssh。服务层不认识 SwiftUI 类型（唯一例外是 `TerminalSession`，它是 `@MainActor ObservableObject`，因为要驱动视图）。

---

## 4. 关键数据流

### 4.1 一条用户消息的完整路径

```
ChatView.ComposerEditor（Return 触发 onSubmit）
 └─► SessionController.sendPrompt(text)                              [MainActor]
      1. 图片先 scp：uploadImages() → SSHClient.uploadFile()；远端临时目录按 shellKind 取
      2. 追加 user ChatMessage；标题仍是「新对话」时用首条文本前 24 字自动改名
      3. isAgentBusy = true；streamBuffer = 新的空 assistant 消息
      4. onEvent = { e in Task { @MainActor in self.handle(e, conversationID: cid) } }
      5. claude / grok → bridge.start(...) 按对话选择和 CLI 默认设置启动或恢复会话
                        bridge.send(text, images:) 向 stdin 写入一行协议消息
         codex → bridge.runOnce(prompt:workdir:onEvent:)
```

**进程怎么起**（`AgentBridge.start`）：

```
buildLaunchCommand(resumeSessionID:)
  claude:  claude -p --input-format stream-json --output-format stream-json --verbose
                  --include-partial-messages --dangerously-skip-permissions
                  --replay-user-messages --forward-subagent-text [--resume <uuid>]
           unix 前缀 "exec "（POSIX 内建，PowerShell 没有）
  grok/codex: bash --noprofile --norc
  └─► ssh.makeExecProcess(cmd, cwd:, forceTTY: false)   ← 拼 ControlMaster 参数 + wrap()
        └─► Process 三根 pipe
              ├─ stdout → LineSplitter.append(data) → handleStdoutLine(line)
              ├─ stderr → handleStderrLine(line)（先 ANSI.strip 再滤装饰行）
              └─ terminationHandler → handleExit(status)
```

`start()` 之后会 `sleep(800ms)` 再看进程还在不在——很多失败（如远端 claude 太老不认 `--include-partial-messages`）表现为**立刻退出**，这里能把它变成可读报错。

### 4.2 流式事件解析

`AgentBridge.parseAgentEvents(_:kind:)` 是**纯函数**，按 `AgentKind` 分派，返回 `ParsedAgentLine`：

```
events                 要发布的事件             provisionalPromptTokens  message_start 的残缺值（先扣住）
callPromptTokens       message_delta 的完整值   finalizesCall            这行结束了一次 API 调用
contextWindow          来自 result.modelUsage   resetsContext            /compact 后基线失效
streamedChars          这行给对话新增的字符数    isProtocol               认得出但故意不出 UI
```

claude 分支处理的 top-level type：

| type / subtype | 产出 |
|---|---|
| `system/init` | `.slashCommands([...])` + `.system("会话已就绪 · <sid前8位>")` |
| `system/status` | `compacting` →「正在压缩上下文…」；`compact_result` → 成功/失败；其余 tick 静默 |
| `system/compact_boundary` | 「上下文已压缩（压缩前 N tokens）」+ `resetsContext = true` |
| `system/api_retry` | `.system("API 重试 a/b status=…")` |
| `system/thinking_tokens` | 静默（正文随后从 `assistant` 来） |
| `assistant` | 拆 content blocks：`text`→`.assistantText`，`thinking`→`.thinking`，`tool_use`→`.toolStart` 或子代理 `.started` |
| `stream_event` | **只喂用量**：`message_start` 存 provisional，`message_delta` 定稿，其余 delta 累 `streamedChars`；一律 `isProtocol` |
| `user` / `result` | 前者里的 `tool_result` → `.toolEnd`；`result` → `.done` + `contextWindow`（subtype == error 时 → `.error`） |

grok 两条路都认：ACP 的 `method: session/update`，和 headless `streaming-json` 逐行事件（`text` / `tool_call` / `tool_call_update`）。codex 走 `parseGeneric`（只认 `text` / `message`）。

**grok 会话摘要（recap）**：主动发 `_x.ai/recap`（`AgentBridge.requestGrokRecap`）——它是**通知**（无 `id`），实测远端不回任何应答，所以是「发出去就不等」；正文**异步**从**另一种通知** `_x.ai/session_notification` 回来（`params.update = {sessionUpdate:"session_recap", summary, auto}`），**同一个 `_meta.eventId` 会被重放**（重新生成时 CLI 会重发上一份摘要，`AgentBridge.consumedGrokNotificationID` 去重）。注意它**不以 `session/update` 结尾**，而 `parseGrokEvents` 原来的分派只看后缀，会把这条通知当协议噪声丢掉；现在多了一道 `GrokACP.parseSessionNotification`（`Services/GrokACP.swift`）。空会话回 `session_recap_unavailable`。

**每次生成的摘要都是一条消息**，追加在 `chatMessages` 末尾（`ChatMessage.isRecap` + `recapUpdatedAt`），所以它按生成顺序排在时间线上：最新一份默认展开，被它顶下来的旧摘要默认收缩、留在当时的位置（`ConversationItem.recap` 仍存最新快照，供 `scheduleRecapIfStale` 判断该不该重算、以及「正在生成摘要」）。**摘要行的角色故意取 `.tool` 而不是 `.assistant`**：正文折叠、工具卡归属、子代理文本拼接那几处都按「最后一条 `.assistant` 就是当前 Agent 气泡」定位，标成 `.assistant` 会让紧随其后的思考 / 工具调用写进摘要行；界面按 `isRecap` 分派（`ChatView.chatRows` 先判 `isRecap`，再按角色分派）。只在 grok 对话出现。

**兜底**（`handleStdoutLine`）：`isProtocol` 直接丢；grok 的非 JSON 行当 `.assistantText`；非 claude/grok 且带 `{`/`[` 的行当 `.system(...)`（截 240 字）；其余当 `.assistantText`。

### 4.3 session_id 续传

界面历史与模型上下文是**两条独立的线**：

- **界面历史**：`ConversationItem.messages`。
- **远端上下文**：Claude 自己的 session。`handleStdoutLine` 每行顺手 `firstJSONString(line, key: "session_id")` → `AgentBridge.sessionId`；`SessionController.handle` 收到 `.system` 时调 `persistClaudeSessionID` 写进 `ConversationItem.claudeSessionID`；重启进程时 `buildLaunchCommand` 拼 `--resume <id>`。**resume 失败**（远端 session 被清理）会清空该字段并 `start(resumeSessionID: nil)` 重开，同时留一条系统提示。

### 4.4 上下文用量：以 CLI 上报为准，中间夹估算

口径与 Claude Code statusline 一致：分子 = `input_tokens + cache_creation_input_tokens + cache_read_input_tokens`（三者互斥，和就是 prompt 大小），分母取 `result.modelUsage[*].contextWindow` 的最大值。`publishContextUsage(from:)` 的状态机：

1. `resetsContext`（`/compact`）→ 清基线。
2. API 调用**开**时 `message_start` 给的是残缺值 → 只存 `provisionalCallTokens`，**不发布**（差在整段 cached prefix 上）；**关**时 `message_delta` → `lastCallTokens = max(已有, callPromptTokens ?? provisional)`，`unmeasuredChars = 0`。
3. 两次上报之间，流出的 `text` / `thinking` / `partial_json` 字符累进 `unmeasuredChars`，按 `charsPerToken = 4` 外推，事件标 `isEstimate: true`。
4. 上报值直发；估算值受 `claimContextPublishSlot()` 限流（400ms / 次）。第二次 turn 起窗口已知，环跟着每次 API 调用走，不必等 `result`。

**不要改用 `result.usage` 求和**——那是整个 turn 的累加，带工具调用的 turn 会按调用次数翻倍。

### 4.5 子代理（Task）分流

```
claude 流里的 assistant → tool_use block
  ├─ 有 parent_tool_use_id → .subagent(.text / .thinking / .toolStart / .toolEnd)
  ├─ 无 parent 且 subagentLaunch(name:input:) 命中（name == "Task"/"Agent" 或 input 有 subagent_type）
  │    → .subagent(.started(toolUseID: callID, ...))，并把 callID 记进 subagentToolUseIDs
  └─ 其余 → 普通 .toolStart / .toolEnd
```

易错点：Task 调用的结果会以**普通 `toolEnd`** 回来，所以 `handleStdoutLine` 要判断 `id ∈ subagentToolUseIDs`，是则改发 `.subagent(.finished)`，**不能**在父回合补一条工具行。

`SessionController.applySubagentEvent` 落库：`.started` 前先 `publishStreamBuffer`（把派生前那句留在卡片上方），再追加一张 `role == .subagent` 的卡片消息；文本 / 思考 / 工具写进对应 `SubagentRun.messages`；`.finished` 同时翻 `SubagentRun.status` 与卡片上的 `SubagentCard.status`。`finishRunningSubagents(runs:messages:status:)` 在 `.done` / `.error` / `stopAgent` 三处兜底，防止用户中断或远端猝死时卡片永远转圈。

---

## 5. 状态管理：SessionController 的工作区机制

`SessionController` 是全应用**唯一的 UI 状态中枢**（44 个 `@Published`，1407 行）。它同时是（a）当前对话的活状态，（b）所有非当前对话的快照仓库。

```
selectConversation(id: A)
  ├─ 先把当前对话的 chatMessages 落盘（persistChatIfNeeded）
  ├─ workspaces[oldID] = captureWorkspace()
  └─ 从 workspaces[A] 恢复，或从 store 的 ConversationItem 新建：
       fresh.chatMessages = conv.messages.map { $0.asChatMessage() }
       fresh.subagents    = (conv.subagents ?? []).map { $0.asSubagentRun() }
     → applyWorkspace(fresh)
     → Task { await ensureConnected(...) }   ← 懒连接
```

`ConversationWorkspace`（`AppModel.swift` 顶部）捕获：`bridge` / `remoteFS` / `terminals` / `activeTerminalID` / `status` / `chatMessages` / `composerText` / `composerImages` / `isAgentBusy` / `bridgeIsStarted` / `remotePath` / `files` / `selectedFilePath` / `editorText` / `editorOriginal` / `fileError` / `agentKind` / `streamBuffer` / `contextUsage` / `subagents` / `openSubagentID` / `showSubagentPanel`。

**最关键的一条纪律**：新增需要跨对话保留的 `@Published`，必须同步**四处**——① `@Published var x` 属性声明；② `ConversationWorkspace` 的字段；③ `captureWorkspace()` 的构造参数；④ `applyWorkspace(_:)` 的赋值。漏掉任何一处，切走再切回来该状态会**静默丢失**（不报错）。

`applyWorkspace` 里有几处「故意不同步」，改时别顺手「修」：

- `ssh`：由 `hostSSH` 按主机管理，只刷新引用，**绝不拆连接**。
- `remoteSlashCommandNames`：每次都重置为 `[]`，避免串台。
- `openSubagentID` / `showSubagentPanel`：会校验指向的子代理是否在本对话，否则置空（不然面板开出空壳）。

另有两个「按主机」而非「按对话」的集合：`hostSSH`（连接）与 `connectedHostIDs` / `connectingHostIDs`（侧边栏状态灯数据源）。`busyConversationIDs` 则是「哪些对话在跑」——切走以后 `isAgentBusy` 已不代表它。

**并发模型**：`SSHClient` / `AgentBridge` 是 `actor`；`SessionController` / `HostStore` / `TerminalSession` / `AppRoot` 是 `@MainActor`；`RemoteFS` / `AgentModelCatalog` / `SSHConfigReader` / `ShellQuoting` / `ImagePasteSupport` 是无状态 struct/enum。跨边界回 UI 一律 `Task { @MainActor in ... }`。`AgentBridge` 两处细节：`LineSplitter` 是 `@unchecked Sendable` + `NSLock`（进程 pipe 回调不在 actor 上）；`runOnce` 用 `withCheckedContinuation` + `ioQueue` 轮询 `isRunning`，而不是阻塞 `waitUntilExit`。

**流式持久化限流**：流式每秒 30–80 个事件，逐个落盘会重编码整棵树。`schedulePersistChat` 合并成**至少间隔 500ms 一次写**（`persistMinInterval`），`.done` / `.error` 这类回合边界立即写；切对话前 `cancelPendingPersist()`，避免刚同步写完又被异步刷一次。

---

## 6. 持久化

位置：`~/Library/Application Support/KingAgent/`。

| 文件 | 内容 |
|---|---|
| `hosts.json` | `[HostProfile]`（含 `sshConfigAlias`） |
| `tree.json` | `{ projects, conversations }`，对话条目**不含** `messages` / `subagents` / `recap` |
| `transcripts/<uuid>.json` | 该对话的消息、子代理、摘要 |
| `backups/` | 元数据保留 5 份、单段正文保留 3 份；`premigration/` 是拆文件前的原件，只留一次 |

`HostStore.save()` 仍会把主机和目录树一起写，但正文只写脏了的那几段，编码和落盘不在主线程。旧文件（正文还在 `tree.json` 里）启动时自动拆走，拆之前先把原文件复制到 `backups/premigration/`。写失败记在 `saveError`，界面上有一条可重试的提示。三个易咬人的点：

- `ConversationItem.subagents` 是**可选的**（`[StoredSubagentRun]?`）。合成的 `init(from:)` 忽略属性默认值，非可选字段会让**所有**旧 `tree.json` 整体解码失败——加新字段请保持这个习惯。
- 侧边栏顺序由 `updatedAt` 驱动，但 `updateConversation` **不再**重盖它。流式输出每次落盘都会改 `messages`，若跟着改时间，这一行会反复顶到最上，SwiftUI 重排侧边栏时会丢掉输入框的焦点和光标。只有用户按下发送（`bringConversationToFront`，此时输入框刚清空）才把对话顶上去。切走落盘、同步 session id、回合结束都不重排。图片字节**不写进 JSON**，只存 `imageCount`，恢复后显示「N 张图片（未随会话持久化）」。

没有 `hosts.json`，或文件里是空数组时，不再写入示例主机。详情栏改走连接向导（地址、`~/.ssh` 私钥或 `~/.ssh/config` 别名、真实 SSH 测试、远端 claude/grok/codex，然后创建第一个项目）。已经存在的 `hosts.json` 原样加载，启动时不改写、不删除。

---

## 7. 远端适配：unix 与 powershell 为什么必须分开

远端默认 shell **在连接时探测一次**并缓存在 `SSHClient.shellKind`（`detectShellKind()`：先试 `$PSVersionTable.PSVersion.ToString()` 匹配 `^\d+\.\d+`；再试 `echo UNIX_OK`；最后用 `$env:OS`）。之后所有命令按 `RemoteShellKind` 分派——两边差异是**语义级**的：

1. **PATH 注入**：unix 用 `export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"`；PowerShell 用 `$env:Path = "…"`，**且必须先设控制台 UTF-8**（`[Console]::OutputEncoding` / `$OutputEncoding`），否则 GBK 主机上返回的 JSON 直接坏掉。
2. **包装方式**：unix 走 `bash -lc '<script>'`（登录 shell 才读到用户 PATH）；PowerShell 不能这么包——Windows OpenSSH 的 DefaultShell 已是 PowerShell，脚本直接透传，只加前缀。
3. **内建命令不存在**：`exec`、`source` 等在 PowerShell 下没有。这就是 `buildLaunchCommand` 对 claude 分支按 `shellKind` 分派、只给 unix 加 `exec ` 前缀的原因。
4. **`cd`**：unix 是 `cd "$HOME"/'sub'`（前导 `~` 必须交给 shell 展开，不能单引号包住）；PowerShell 是 `Set-Location (Join-Path $HOME 'sub')`，且 `/` 要换 `\`。
5. **远程文件和进程状态**用 Python 或 PowerShell 脚本处理。PowerShell 启动 Agent 时依次探测 `python`、`python3` 和 `py -3`。Unix 写文件用临时文件与 `os.replace`，PowerShell 用 `[IO.File]::WriteAllBytes`。

`Support/ShellQuoting.swift` 就是这层适配：`quote`（POSIX 单引号，`'` → `'\''`）、`psQuote`（`'` → `''`）、`wrapLoginShell`、`cdCommand` / `cdPrefix`、`agentPathPrefix` / `psPathPrefix`，以及 `ANSI.strip`（手写状态机，处理 CSI 与 OSC/BEL/ST）。

**硬约束**：远端命令一律经 `SSHClient.run` / `makeExecProcess`（内部会调 `ShellQuoting.wrap`）；手写拼接会破坏引号转义与 PATH 注入。每条新命令都要**同时**覆盖两个分支。

---

## 8. 源码地图

```
Package.swift    swift-tools-version 6.0；macOS 15+；唯一依赖 SwiftTerm 1.20.0；
                 Resources/ 下 4 张 png 用 .copy 打进 bundle
run              → scripts/run.sh 的便捷入口
scripts/run.sh   export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer; swift run
scripts/*.py     手工探测脚本（见 §9）

Sources/KingAgent/
  KingAgentApp.swift      @main；设 .regular 激活策略（否则 SPM 可执行文件的窗口会「隐身」）；
                          运行时设 Dock 图标；WindowGroup + .hiddenTitleBar
  AppModel.swift          SessionController（@MainActor，45 个 @Published，1413 行）
                          + ConversationWorkspace + ConnectionStatus
  Models/AgentKind.swift      claude/grok/codex；displayName/systemImage/brandIcon/remoteBinary
  Models/ChatModels.swift     ChatRole, ToolCallRecord, SubagentStatus, SubagentCard,
                              SubagentRun, AttachedImage, ChatMessage, ContextUsage, SubagentEvent,
                              RemoteAgentEvent
  Models/HostProfile.swift    主机档案 + sshConfigAlias 与 sshTarget 的取舍
  Models/RemoteFSModels.swift RemoteFileEntry
  Models/SidebarModels.swift  ProjectItem, ConversationItem（claudeSessionID / subagents）、
                              StoredChatMessage / StoredToolCall / StoredSubagentCard / StoredSubagentRun
  Models/SlashCommands.swift  斜杠命令目录 + query(from:) / resolved(remoteNames:)
  Services/SSHClient.swift    actor；ControlMaster 多路复用、shellKind 探测、run / makeExecProcess /
                              uploadFile / wrap
  Services/AgentBridge.swift  actor，778 行；进程托管 + parseAgentEvents / ParsedAgentLine + 用量估算
                              + LineSplitter
  Services/RemoteFS.swift     struct；目录列表 / 读写文件（两个 shell 分支各一套脚本）
  Services/AgentModelCatalog.swift  读取远端 Agent 的原生模型列表和思考档位
  Services/HostStore.swift    @MainActor；三级模型。元数据在 hosts.json / tree.json，正文在 transcripts/
  Services/SSHConfigReader.swift  按 ssh 语义解析 ~/.ssh/config（Include/Match/通配/排除）
  Services/TerminalSession.swift  @MainActor；openpty + posix_spawn ssh -tt，原始字节 + 512KB backlog
  Support/ShellQuoting.swift      引号、登录 shell 包装、cd、PATH 前缀 + ANSI.strip
  Support/ImagePasteSupport.swift 剪贴板图片识别/抓取、缩放（最长边 2048）、png↔jpeg 选择
  Support/SyntaxHighlight.swift   极简语法高亮：注释/字符串/数字/关键字，按围栏语言挑词法表
  Views/ContentView.swift     AppRoot（store + session + 各 sheet 开关）、NavigationSplitView、
                              .inspector 挂 SubagentPanelView、三个 sheet、HeaderView
  Views/SidebarView.swift     三级扁平树 + HostEditSheet / RenameConversationSheet /
                              NewConversationSheet + 悬停高亮修饰器
  Views/ProjectEditSheet.swift  项目弹窗（`isAdding` 两态）：新增＝项目名 + 远端目录浏览器
                              （ProjectBrowserModel），只建项目不建对话；编辑＝改名、路径只读。
                              浏览用独立 ControlMaster socket 的短命 SSHClient
  Views/ChatView.swift        1363 行；聊天区 + composer + Markdown + 工具卡 + 图片 + 用量环 + 斜杠菜单
  Views/SubagentView.swift    【未跟踪】SubagentCardView / SubagentPanelView / 列表 / 详情
  Views/TerminalView.swift    SwiftTerm 终端、多标签、TerminalEmulatorStore、TerminalEmulator
  Views/FilesView.swift       远程文件浏览 + 简易编辑器（**当前无入口**）
  Views/MarkdownText.swift    MarkdownBody（分段：正文片段→MarkdownRenderer + MarkdownNSTextView，
                              代码块→MarkdownCodeBlock）+ MarkdownParser 块解析
                              + MarkdownLayoutManager（行内代码的圆角底色自绘）
  Views/AgentKindIcon.swift   品牌图标（模板 / 原色）与 SF Symbol 回退，图片预缩放 16pt
```

---

## 9. 运行方式

`./run`（等价于 `scripts/run.sh`）就是 `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` 后 `exec swift run`。

**为什么必须用完整 Xcode 工具链**：CommandLineTools 缺 `SwiftUIMacros`，`@State` / `@Observable` 这类宏会直接编译失败。裸跑 `swift run` 时看到的报错**通常不是根因**，别顺着它去改代码。手动跑先 `export DEVELOPER_DIR=...`，或 `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`。

**没有测试目标**，`swift test` 是空的。`scripts/*.py` 是手工探测脚本，需要 `~/.ssh/id_rsa` 和真实可达的主机：`e2e_ssh_smoke.py`（ControlMaster / FS / 原生模型目录和 Agent 是否存在的端到端烟测）、`e2e_fs.py`（按 `RemoteFS` 的命令形状跑文件读写往返）、`probe_claude_stream.py`（探测 claude `stream-json` 协议）、`probe_fs_terminal.py`（unix 与 Windows PowerShell 两边行为）、`verify_powershell_remote.py`（PowerShell 分支命令形状）、`verify_remote_quoting.py`（引号与 `cd` 前缀）。Windows 目标不写在仓库里，三个会连 Windows 的脚本（`e2e_fs.py`、`probe_fs_terminal.py`、`verify_powershell_remote.py`）都读环境变量 `KA_WINDOWS_SSH_HOST`（形如 `user@host`）。

`SwiftTerm` 的用途：**真终端模拟器**。`TerminalSession` 只管 PTY 字节收发，VT/xterm 序列解析、颜色、光标定位、TUI 渲染全交给 SwiftTerm 的 `TerminalView`（在 `TerminalView.swift` 里 alias 成 `STTerminalView`，以免和自己的视图重名）。

---

## 10. 改代码时容易踩的坑

1. **新增 `@Published` 要同步四处**（见 §5），漏了就静默丢状态。
2. **连接类状态不要放进工作区**：`SSHClient` 按主机共享（`hostSSH`），`bridge` / `remoteFS` / `terminals` 才每对话一份。放错层级会让同一主机的多个对话互相拆掉连接。
3. **别手写远端命令**，走 `SSHClient.run` / `makeExecProcess`，并同时覆盖两个 shell 分支。
4. **保持流式消息 id 稳定**：流式期间是原地改写最后一条消息而非追加新行，视图靠 `chatRows` 的位置 id 稳定；改消息 id 会导致整块重建、滚动条乱跳。
5. **`isProtocol` 必须守住**：开了 `--include-partial-messages` 后每个 token 一行，漏标就会把协议噪声刷进聊天区。
6. **聊天区只显示白名单 system 事件**（`shouldShowSystemMessage`：含 `API` / `重试` / `error` / `Error` / `失败` / `压缩` / `就绪`）。新加的系统提示不含这些词就不出现在界面上。
7. **远端 stderr 是脏的**：PowerShell 会混入 `~~~~`、`Line |`、`ssh-cmd-` 残片，已有两层过滤（`handleStderrLine` + `SessionController.compactError`）；加远端命令时预期会拿到噪声。
8. **`ChatRole.tool` 目前没有任何代码产生**（工具调用挂在 assistant 消息的 `toolCalls` 上），但视图的 `roleTitle` / `iconName` / `iconColor` 仍留着这个分支。

---

## 11. 已知缺口

以下是**当前代码的真实状态**，不是猜测：

- **`AppRoot.showProjectEditor` / `editingProject` / `isAddingProject` 现在是项目弹窗的唯一入口**：`SidebarView` 的「添加项目」置 `isAddingProject = true`、「⋯ → 编辑项目」置 `false`，`ContentView` 的 `.sheet` 打开 `ProjectEditSheet`。编辑只调 `HostStore.renameProject`，**路径只显示不写回**（`ProjectItem.remotePath` 不在编辑路径上）。`NewConversationSheet` 的「新项目目录」分支仍用于「新建对话」入口。
- **若干死代码**：`AgentBridge.parseAgentLine(_:kind:)`（无调用者，`parseAgentEvents` 才是唯一在用入口）、`RemoteAgentEvent.textDelta`（`AppModel` 两个 switch 都处理了，但没有解析器会发出它）、`SlashCommands.matches(for:)`（ChatView 自己内联了同样的过滤）、`AgentKind.remoteBinary`（无人引用）。

---

## 12. 安全边界

- SSH 全部 `BatchMode=yes`：**界面里不会提示密码**，必须预先配好密钥或 ssh-agent。
- `StrictHostKeyChecking=accept-new` 会在首次连接时接受主机密钥。
- 远端 Claude 以 `--dangerously-skip-permissions` 启动，等于把该主机全权交给模型。**只连可信主机**。
