# Fork（从当前对话分叉出新对话）实现计划

## 实现记录（2026-12-01）

阶段 0 的取舍按这次实现要求定死，不再等待单独拍板。和原文建议不一致的地方写在这里。

1. **分叉点两者都做。** 侧边栏「分叉对话」复制整段记录。消息右键「从此处分叉」复制到该消息（含）。原文阶段 5 曾把按消息分叉标成先不做。
2. **方案 A。** 点击只新建本地对话并标 `forkPending`。第一条消息才去调远端分叉。Claude 在这之前不会被 `startPersistentClaude` 拉起空进程，否则第一条发送会看到进程已在跑而跳过分叉。
3. **同一个项目、同一种 Agent、标题加「（分叉）」。** 不建 worktree。横幅写明与父对话共享工作目录。
4. **父链接。** `forkParentID` 落盘。分叉出的对话在侧边栏有分支图标，聊天区顶部是可点的「从「父标题」分叉」。父对话删了就显示「父对话已删除」。
5. **正在跑的对话不能分叉。** 菜单禁用，`ConversationFork.make(busy:)` 也拒绝。

远端能力按 2026-12-01 的文档核对，不靠猜：

| Agent | 文档里的真分叉 | 本应用怎么用 |
|---|---|---|
| Claude Code | [`--fork-session`](https://code.claude.com/docs/en/cli-reference) 必须配 `--resume` / `--continue`，原会话 id 不变。`--session-id <uuid>` 指定子会话。`--resume-session-at <chain entry>`（print mode）保留到该 entry（含）。 | 整段：`--resume <父id> --fork-session --session-id <子uuid>`。按消息：再加 `--resume-session-at`。用户消息用本应用发出的 uuid；助手回合用**下一条**用户消息的 `claudeRewindAnchor`（该回合最后一条 chain entry）。没有锚点就改文字重放，并在横幅说明。 |
| Grok | `_x.ai/session/fork` 的必填字段仍是 `sourceSessionId`、`sourceCwd`、`newCwd`。上游还有未在本应用验证的 `targetPromptIndex`。fork 不把子会话放进当前进程，必须再 `session/resume` 一次，不能 resume 两次。 | 整段（侧边栏，或截到当前末尾）走这三字段，`newCwd` 与 `sourceCwd` 相同，然后在同一进程 resume 子 id。按某条更早的消息分叉**不**传 `targetPromptIndex`，改为文字重放，横幅写明原因。 |
| Codex | 官方有 [`codex exec fork <SESSION_ID>`](https://learn.chatgpt.com/docs/cli/reference.md)，会复制已保存会话并留下原 transcript。 | 本应用的 Codex 仍是 `runOnce` / `codex exec`，**不保存会话 id**，所以调不到 `codex exec fork`。分叉只复制本地记录，第一条消息前重放文字。横幅写明这个限制，以及之后的调用仍是独立进程。 |

分叉 RPC / 启动失败时不静默开一个空上下文：改成重放，横幅改成失败说明，父会话 id 不动。

验证落在 `scripts/verify_fork.py`（旧 `tree.json` 解码、截断、父子落盘、Claude/Grok 参数字符串）。不另加会连真主机的 `probe_agent_fork.py`：仓库里的探测脚本需要 `~/.ssh/id_rsa` 和可达主机，这次的参数断言以文档和上面的字符串为准。

## 一、现状核查结论

**仓库里 fork 功能为零。** `Sources/` 全树没有 `fork` 相关代码，侧边栏对话右键菜单只有
「重命名」「删除对话」（`Views/SidebarView.swift:220`）。构建基线干净（`swift build` 通过）。

但**两个远端 CLI 都已经原生支持 fork**，且我在本机实测通过：

| 项 | Grok 1.0.34 | Claude Code 2.1.270 |
|---|---|---|
| 分叉方式 | ACP RPC `_x.ai/session/fork` | 启动参数 `--resume <id> --fork-session --session-id <newUuid>` |
| 调用形态 | 进程内 JSON-RPC 请求 | 新进程 |
| 返回新 id | `result.newSessionId` | `system/init` 事件的 `session_id` |
| 实测子会话带历史 | ✅ 子会话答出父会话的暗号 | ✅ 同上 |
| 实测父会话不受影响 | ✅ 父会话仍按原 id 回答 | ✅ 父会话 id 不变 |

### Grok 侧实测细节（必须照做，猜参数会报错）

`_x.ai/session/fork` 的参数名是逐步报错试出来的，**三个字段都不能少、都不叫 `sessionId`**：

```json
{"sourceSessionId": "<父会话 id>", "sourceCwd": "<父会话 cwd>", "newCwd": "<新会话 cwd>"}
```

- 少 `sourceSessionId` → `missing field 'sourceSessionId'`
- 少 `sourceCwd` → `missing field 'sourceCwd'`
- 少 `newCwd` → `missing field 'newCwd'`
- 成功 → `{"newSessionId": "...", "chatMessagesCopied": 7, "updatesCopied": 3, "planStateCopied": false, "newCwd": "...", "parentSessionId": "..."}`

三个关键约束，都已实测：

1. **`_x.ai/session/fork` 不在 ACP 的 `initialize` 能力清单里。** `agentCapabilities.sessionCapabilities`
   只宣告 `list` / `resume` / `close`，`_x.ai/*` 这组是 SpaceXAI 扩展、文档明说「非穷尽、以运行期为准」。
   所以**不能靠探测能力来决定是否显示 fork 入口**，只能调用后按错误分支处理。
2. **fork 之后子会话不在本进程的活动会话表里。** 直接 `session/prompt` 子 id 会得到
   `unknown session id`；必须先在**同一进程**里 `session/resume` 子 id，之后才能 prompt。
   这一步会改变进程的「当前会话」。
3. **新进程里也能 `session/resume` 子 id 并正常用**（跨进程可恢复，与现有 `grokSessionID` 落盘机制一致）。

`session/fork`（不带 `_x.ai/` 前缀）返 `Method not found`；`x.ai/session/fork` 同样。只有下划线前缀那个有效。

### Claude 侧实测细节

`--fork-session` 必须与 `--resume` 搭配才生效，且**要自己用 `--session-id <uuid>` 指定子会话 id**
（否则 CLI 自己生成，得从 `system/init` 抓）。当前 `buildLaunchCommand` 的 claude 分支
（`Services/AgentBridge.swift:316`）只拼了 `--resume`，没有 fork 通路。

### codex 侧

codex 走 `runOnce`（`AppModel.swift:1056`），**没有持久会话、没有 session id**，因此没有「分叉上下文」的对象。
第一版明确不支持 codex fork。

---

## 二、需要用户拍板的取舍（不猜，列出来）

1. **分叉点 = 当前末尾，还是可以选历史某条消息？**
   两端 CLI 的分叉都是「到此刻为止」。Grok 有 `x.ai/rewind/*`（文档提到 `rewind_points.jsonl`）
   但**我没实测，不能当已具备的能力**。第一版建议只做「从当前末尾分叉」，理由：不需要远端裁剪，
   两边 CLI 都直接支持，行为可预期。若要「从某条历史消息分叉」，工作量翻倍且 Grok 侧需另做实测。
2. **子对话落在哪儿？** 我倾向：同一个项目、同一个 Agent 种类、标题加后缀 `（分叉）`，
   作为兄弟对话插在侧边栏同一项目下。这符合「分支」的心智模型，也用足了现有
   `ConversationItem` 结构。
3. **分叉是否需要选 worktree？** Grok 命令行 `/fork` 有 `--worktree` 概念，但**我们这条 ACP 路径上没有
   worktree 参数**（`newCwd` 我实测传同一个目录即可）。第一版不做 worktree，远端文件共享同一份工作区，
   这点必须在 UI 上说清（否则用户以为文件也隔离了）。
4. **Grok 子会话何时真正创建？** 见下面「三个实现方案」——这是本功能最大的分歧点。

---

## 三、三个实现方案（Grok 侧成本差异巨大）

**方案 A：惰性分叉（推荐）**
点「分叉」时只做**本地**动作：新建 `ConversationItem`，复制历史消息，清空 `grokSessionID` /
`claudeSessionID`，标记 `forkParentID`。等到用户**在这个新对话里发出第一条消息**时，才真正调
`_x.ai/session/fork`（或 claude 的 `--fork-session`）把远端上下文接上。
- 优点：必须起新进程，而方案 A 把「起进程」和「发消息」这件事合并成一次，没有额外往返；
  用户分叉完就放下不聊，也不会白发一次 fork RPC。
- 缺点：需要把「本对话还没跟远端绑定、第一条消息要走 fork 而不是 session/new」这条状态
  存进 `ConversationItem`，并在 `ensureConnected` / `startPersistent*` 里分支处理。

**方案 B：立即分叉**
点「分叉」就为了拿一个新 id 拉起一次 grok 进程、调 fork、再停掉。用户真发消息时还要再拉一次。
- 优点：分叉完成即可见（能显示「已从 X 分叉」）。
- 缺点：每个分叉动作都要额外一次进程启停 + RPC，而这些只为拿一个 id；用户点完不用还白付。

**方案 C：只在 Grok 交互式会话里改路子**
不实现 UI，只把 `/fork` 作为 slash command 转发。现有代码已支持转发远端 slash 命令。
- 优点：几乎不用写代码。
- 缺点：用户拿不到「侧边栏多一个对话」的效果，而且并发写同一会话，与现有 `grokSessionID` 单一绑定冲突。

**我的建议是 A**，但它需要在数据模型上引入「待分叉」状态；如果用户要「点完立刻看到新对话已就绪」，
就要接受 B 的成本。

---

## 四、分阶段计划

### 阶段 0：确认取舍（阻塞）
回答上面「二」的 4 个问题，尤其是分叉点与方案 A/B 的取舍。**在这之前不动代码。**

### 阶段 1：数据模型（可独立验证）
- `Models/SidebarModels.swift` 的 `ConversationItem` 增加两个**可选**字段（理由同 `subagents`：
  合成 `init(from:)` 会忽略默认值，非可选字段会让所有旧 `tree.json` 解码失败）：
  - `forkParentID: UUID?`
  - `forkPending: Bool?`（方案 A 下表示「本地已分叉、远端尚未绑定」）
- `Services/HostStore.swift` 增加分叉用的构造入口（不要直接改 `createConversation`，
  避免把 fork 特有字段扩散到普通新建路径）。
- **验证**：`swift build` 通过；用旧 `tree.json` 启动不丢数据（`~/Library/Application Support/KingAgent/tree.json`
  里塞一条没有新键的对话，重开应正常）。

### 阶段 2：AgentBridge 增加 fork 能力（可用脚本先验，不必等 UI）
- Grok：新增 `func forkSession(from:sourceCwd:newCwd:) async throws -> String`，
  内部走现有 `grokRPC("_x.ai/session/fork", ...)`（`AgentBridge.swift:610` 那个私有方法已有超时与
  错误解析），返回 `newSessionId`。注意 `grokRPC` 已是私有且带 continuation 管理，不要另起一套。
- 关键：fork 后要让桥的「当前会话」指向子会话。要么在 `forkSession` 内部续上 `session/resume`
  （实测必需），要么让调用方在起新进程时用 `session/resume <子id>` 接回——两者都行，
  但**必须选一个并写清注释**，不能两边都做（会有两次 resume）。
- Claude：`buildLaunchCommand` 的 claude 分支增加 fork 形态，拼
  `--resume <父id> --fork-session --session-id <新uuid>`。新 uuid 由调用方生成并回写
  `claudeSessionID`，这样不依赖从 `system/init` 抓取。
- **验证**：写一个 `scripts/probe_agent_fork.py`（照 `scripts/probe_claude_stream.py` 的形状），
  在真实主机上：建会话 → 喂暗号 → fork → 在子会话问暗号 → 断言答出。
  这是我本次用的验证方法，可直接固化成仓库脚本。

### 阶段 3：SessionController 的分叉动作
- 新增 `func forkConversation(id:store:)`：
  1. 若该对话正在跑（`busyConversationIDs` 命中）→ 拒绝并提示，理由：fork 一个正在跑回合的会话，
     复制到的历史与远端不一致。
  2. 新建 `ConversationItem`（同 host / project / agentKind，标题加后缀），复制
     `messages` / `subagents` / `recap`，`forkParentID` 指向源对话。
  3. 方案 A：置 `forkPending`，清空 session id；方案 B：立即调阶段 2 的 fork。
- 注意**四处同步**（AGENT.md 硬性约束）：如果 fork 引入新的 `@Published` 字段，
  属性声明 / `ConversationWorkspace` / `captureWorkspace()` / `applyWorkspace()` 都要改。
  尽量不加新的 `@Published`——`forkPending` 属于持久化模型而非工作区状态，
  应当存在 `ConversationItem` 上，避免踩这条坑。
- **验证**：分叉后切走再切回、重启 App，确认新对话的历史与 `forkParentID` 都还在。

### 阶段 4：UI
- `Views/SidebarView.swift:220` 的对话右键菜单加「分叉对话」（放在「重命名」之上）。
  需要 `root`（`AppRoot`）配合的地方参考现有 `openNewConversationSheet` 的写法。
- 分叉出的对话在侧边栏给一个可辨识标记（如标题后的分支图标），避免和普通对话混淆。
- 菜单项在「对话正在跑」时应禁用，而不是点了才报错。
- **验证（按用户规则，UI 改动必须真跑）**：`./run` 启动 App，实际
  1. 对一个 claude 对话点分叉 → 新对话出现 → 在新对话发消息 → 确认它记得分叉前的内容；
  2. 对 grok 对话重复同样操作；
  3. 确认父对话仍能继续对话且上下文未丢（这是最容易回归的一点）；
  4. 确认分叉出来的对话重启 App 后仍能续传上下文。

### 阶段 5（可选，先不做）：从历史某条消息分叉
取决于阶段 0 的取舍。Claude 侧可以用 `--resume` + 本地裁剪后的历史走新会话；
Grok 侧需要先实测 `x.ai/rewind/*` 或 `_x.ai/compact_conversation` 能不能按点裁剪，
**未实测前不要写进计划当成已可行**。

---

## 五、风险与注意事项

1. **`_x.ai/session/fork` 是未公开扩展**，`initialize` 不宣告。CLI 升级可能改名或改参数。
   调用失败要有清晰降级提示（可回落到「新会话 + 本地历史可见」），不能静默变成空上下文——
   这正是 `startPersistentGrok` 当年踩过的坑（曾用 `session/new` 兜底，静默丢掉原会话）。
2. **fork 产出的子会话 id 必须落盘。** Grok 的 ACP 会话 id 只在内存里，
   不写 `ConversationItem.grokSessionID`，重开必丢——AGENT.md 已就此立过规矩，
   分叉路径必须遵守同一套写法（`persistGrokSessionID` 的「已有 id 一律不回写」也要一并遵守）。
3. **fork 不隔离远端文件。** 子对话与父对话共享同一份工作目录，文件改动互相可见。
   UI 必须说明，否则这是用户最容易误解的地方。
4. **正在跑的对话不能 fork**（历史与远端不一致），需要在 UI 与控制器两处都拦。
5. **codex 无持久会话**，第一版不支持，UI 上应对 codex 对话隐藏或禁用该项。
