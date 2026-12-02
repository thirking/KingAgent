import Foundation

/// Data-model and CLI-flag checks for conversation fork. No remote host.
@main
struct ForkHarness {
    static func main() async throws {
        try await MainActor.run { try run() }
        print("FORK HARNESS PASSED")
    }

    @MainActor
    static func run() throws {
        try verifyOldTreeDecodes()
        try verifyRoundTrip()
        try verifyClaudeFullAndPartial()
        try verifyGrokAndCodex()
        try verifyFlagsAndReplay()
        #if canImport(Combine)
        try verifyStoreKeepsParent()
        #endif
    }

    static func verifyOldTreeDecodes() throws {
        let parent = sample(kind: .claude, title: "旧对话", session: "sess-old")
        let data = try JSONEncoder().encode(parent)
        var object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        for key in [
            "forkParentID", "forkPending", "forkRemoteBinding", "forkSourceSessionID",
            "forkChildSessionID", "forkResumeAnchor", "forkNote",
        ] {
            object.removeValue(forKey: key)
        }
        let stripped = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(ConversationItem.self, from: stripped)
        precondition(decoded.id == parent.id, "去掉分叉字段后对话 id 应还在")
        precondition(decoded.title == "旧对话")
        precondition(decoded.claudeSessionID == "sess-old")
        precondition(decoded.forkParentID == nil)
        precondition(decoded.forkPending == nil)
        precondition(decoded.forkRemoteBinding == nil)
        precondition(decoded.messages.count == parent.messages.count)
        print("PASS: 旧 tree.json 没有分叉字段时仍能解码")
    }

    static func verifyRoundTrip() throws {
        let source = sample(kind: .claude, title: "规划", session: "parent-1")
        let messages = [
            user("先做分叉", id: "user-1"),
            ChatMessage(role: .assistant, text: "好"),
        ]
        let child = try ConversationFork.make(
            source: source, messages: messages, subagents: [], through: nil,
            busy: false, childSessionID: "child-1"
        )
        let data = try JSONEncoder().encode(child)
        let decoded = try JSONDecoder().decode(ConversationItem.self, from: data)
        precondition(decoded.forkParentID == source.id)
        precondition(decoded.forkPending == true)
        precondition(decoded.forkRemoteBinding == .claudeFork)
        precondition(decoded.forkSourceSessionID == "parent-1")
        precondition(decoded.forkChildSessionID == "child-1")
        precondition(decoded.claudeSessionID == nil, "子对话不能抄父会话 id")
        precondition(decoded.messages.map(\.text) == ["先做分叉", "好"])
        precondition(decoded.title == "规划（分叉）")
        print("PASS: 分叉字段往返编码后仍在，且不复制父会话 id")
    }

    static func verifyClaudeFullAndPartial() throws {
        let source = sample(kind: .claude, title: "规划（分叉）", session: "parent-1")
        var first = user("第一问", id: "user-1")
        let assistant = ChatMessage(role: .assistant, text: "第一答")
        var second = user("第二问", id: "user-2")
        second.claudeRewindAnchor = "entry-after-first-turn"
        let tail = ChatMessage(role: .assistant, text: "第二答")
        let messages = [first, assistant, second, tail]

        let whole = try ConversationFork.make(
            source: source, messages: messages, subagents: [], through: nil,
            busy: false, childSessionID: "child-whole"
        )
        precondition(whole.title == "规划（分叉）", "后缀不重复叠加")
        precondition(whole.forkResumeAnchor == nil)
        precondition(whole.forkRemoteBinding == .claudeFork)
        precondition(whole.messages.count == 4)
        precondition(whole.forkNote?.contains("共享同一工作目录") == true)

        let atFirst = try ConversationFork.make(
            source: source, messages: messages, subagents: [], through: first.id,
            busy: false, childSessionID: "child-cut"
        )
        precondition(atFirst.messages.map(\.text) == ["第一问"])
        precondition(atFirst.forkResumeAnchor == "user-1", "用户消息分叉用它自己的 uuid 做 --resume-session-at")
        precondition(atFirst.forkRemoteBinding == .claudeFork)

        let atAnswer = try ConversationFork.make(
            source: source, messages: messages, subagents: [], through: assistant.id,
            busy: false, childSessionID: "child-turn"
        )
        precondition(atAnswer.messages.map(\.text) == ["第一问", "第一答"])
        precondition(atAnswer.forkResumeAnchor == "entry-after-first-turn")

        first.claudeUserMessageID = nil
        let noAnchor = [first, assistant]
        let replay = try ConversationFork.make(
            source: source, messages: noAnchor, subagents: [], through: first.id,
            busy: false, childSessionID: "unused"
        )
        precondition(replay.forkRemoteBinding == .replay)
        precondition(replay.forkChildSessionID == nil)
        precondition(replay.forkNote?.contains("--resume-session-at") == true)

        var pending = source
        pending.claudeSessionID = nil
        pending.forkPending = true
        pending.forkSourceSessionID = "grandparent"
        pending.forkResumeAnchor = "kept-entry"
        pending.forkRemoteBinding = .claudeFork
        let inherited = try ConversationFork.make(
            source: pending, messages: [user("只此一句", id: "u")], subagents: [],
            through: nil, busy: false, childSessionID: "child-inherit"
        )
        precondition(inherited.forkSourceSessionID == "grandparent")
        precondition(inherited.forkResumeAnchor == "kept-entry", "尚未绑定的父分叉要把截断锚点传下去")

        let runA = SubagentRun(id: UUID(), toolUseID: "t1", name: "甲", subagentType: "explore", prompt: "a")
        let runB = SubagentRun(id: UUID(), toolUseID: "t2", name: "乙", subagentType: "explore", prompt: "b")
        var withCard = user("派了子代理", id: "user-card")
        withCard.subagent = SubagentCard(runID: runA.id, name: "甲", status: .done)
        let later = ChatMessage(role: .assistant, text: "还有一轮")
        laterTurn: do {
            var laterUser = user("下一轮", id: "user-next")
            laterUser.subagent = SubagentCard(runID: runB.id, name: "乙", status: .done)
            let cut = try ConversationFork.make(
                source: source,
                messages: [withCard, later, laterUser],
                subagents: [runA, runB],
                through: withCard.id,
                busy: false,
                childSessionID: "child-sub"
            )
            precondition(cut.subagents?.map(\.id) == [runA.id], "截断后只保留分叉点之前的子代理")
            let all = try ConversationFork.make(
                source: source,
                messages: [withCard, later, laterUser],
                subagents: [runA, runB],
                through: nil,
                busy: false,
                childSessionID: "child-all"
            )
            precondition(all.subagents?.map(\.id) == [runA.id, runB.id])
        }

        do {
            _ = try ConversationFork.make(
                source: source, messages: messages, subagents: [], through: nil, busy: true
            )
            preconditionFailure("正在跑的对话必须拒绝分叉")
        } catch ConversationFork.Failure.busy {
        }
        do {
            _ = try ConversationFork.make(
                source: source, messages: messages, subagents: [], through: UUID(), busy: false
            )
            preconditionFailure("找不到的消息必须拒绝")
        } catch ConversationFork.Failure.missingMessage {
        }
        print("PASS: Claude 整段分叉、按消息截断、锚点继承、子代理裁剪、忙碌拒绝")
    }

    static func verifyGrokAndCodex() throws {
        var grok = sample(kind: .grok, title: "Grok", session: nil)
        grok.grokSessionID = "grok-parent"
        grok.claudeSessionID = nil
        let early = user("早", id: "g1")
        let late = ChatMessage(role: .assistant, text: "晚")
        let full = try ConversationFork.make(
            source: grok, messages: [early, late], subagents: [], through: nil, busy: false
        )
        precondition(full.forkRemoteBinding == .grokFork)
        precondition(full.forkSourceSessionID == "grok-parent")
        precondition(full.grokSessionID == nil)
        precondition(full.forkNote?.contains("sourceSessionId") == true)
        precondition(full.forkNote?.contains("_x.ai/session/fork") == true)

        let partial = try ConversationFork.make(
            source: grok, messages: [early, late], subagents: [], through: early.id, busy: false
        )
        precondition(partial.forkRemoteBinding == .replay)
        precondition(partial.messages.map(\.text) == ["早"])
        precondition(partial.forkNote?.contains("targetPromptIndex") == true, "未验证的按点裁剪必须写明")

        var codex = sample(kind: .codex, title: "Codex", session: nil)
        codex.codexSandbox = .readOnly
        codex.thinkingEffort = .low
        let forked = try ConversationFork.make(
            source: codex,
            messages: [user("记住暗号", id: nil), ChatMessage(role: .assistant, text: "青鸟")],
            subagents: [],
            through: nil,
            busy: false
        )
        precondition(forked.forkRemoteBinding == .replay)
        precondition(forked.forkPending == true)
        precondition(forked.forkSourceSessionID == nil)
        precondition(forked.forkNote?.contains("codex exec fork") == true)
        precondition(forked.forkNote?.contains("不保存会话 id") == true)
        precondition(forked.codexSandbox == .readOnly, "分叉应保留 Codex 沙箱档位")
        precondition(forked.thinkingEffort == .low)

        let empty = try ConversationFork.make(
            source: codex, messages: [], subagents: [], through: nil, busy: false
        )
        precondition(empty.forkPending == false)
        precondition(empty.forkParentID == codex.id)
        print("PASS: Grok 整段走 fork RPC，按消息改为重放；Codex 标明没有会话 id")
    }

    static func verifyFlagsAndReplay() throws {
        let flags = ConversationFork.claudeForkFlags(
            parentSessionID: "parent-id", childSessionID: "child-id", anchor: "anchor-id"
        )
        precondition(flags == " --resume parent-id --fork-session --session-id child-id --resume-session-at anchor-id")
        let whole = ConversationFork.claudeForkFlags(
            parentSessionID: "parent-id", childSessionID: "child-id", anchor: nil
        )
        precondition(whole == " --resume parent-id --fork-session --session-id child-id")
        precondition(!whole.contains("resume-session-at"))

        let params = ConversationFork.grokForkParams(sourceSessionID: "sid", cwd: "/work")
        precondition(params == [
            "sourceSessionId": "sid",
            "sourceCwd": "/work",
            "newCwd": "/work",
        ])
        precondition(params["sessionId"] == nil)

        precondition(ConversationFork.parentLinkTitle("规划") == "从「规划」分叉")
        let settled = ConversationFork.settledNote(for: .claudeFork)
        precondition(settled.contains("--fork-session"))
        precondition(settled.contains(ConversationFork.sharedWorkdirNote))

        let history = [
            user("暗号是青鸟", id: "u"),
            ChatMessage(role: .assistant, text: "记下了"),
            ChatMessage(role: .system, text: "这行不该重放"),
        ]
        let prompt = ConversationFork.replayPrompt(history: history, prompt: "暗号是什么")
        precondition(prompt.contains("暗号是青鸟"))
        precondition(prompt.contains("记下了"))
        precondition(prompt.contains("暗号是什么"))
        precondition(!prompt.contains("这行不该重放"))

        let huge = ChatMessage(role: .user, text: String(repeating: "甲", count: 20_000))
        let clipped = ConversationFork.replayPrompt(history: [huge], prompt: "继续", limit: 100)
        precondition(clipped.contains("较早的记录已截断"))
        precondition(clipped.contains("继续"))
        print("PASS: Claude / Grok 参数与重放文本")
    }

    #if canImport(Combine)
    @MainActor
    static func verifyStoreKeepsParent() throws {
        let store = HostStore()
        let host = HostProfile(name: "测试主机", host: "127.0.0.1", user: "tester")
        store.upsert(host)
        let project = store.upsertProject(
            ProjectItem(hostID: host.id, name: "测试项目", remotePath: "~/work")
        )
        var parent = store.createConversation(
            hostID: host.id, projectID: project.id, agentKind: .claude, title: "父对话"
        )
        parent.claudeSessionID = "live-parent"
        parent.messages = [StoredChatMessage(from: user("原来的", id: "p"))]
        store.updateConversation(parent)
        let child = try ConversationFork.make(
            source: parent,
            messages: [user("原来的", id: "p"), ChatMessage(role: .assistant, text: "回复")],
            subagents: [],
            through: nil,
            busy: false,
            childSessionID: "live-child"
        )
        store.addForkedConversation(child)
        let reloaded = HostStore()
        let loadedParent = reloaded.conversation(id: parent.id)
        let loadedChild = reloaded.conversation(id: child.id)
        precondition(loadedParent?.claudeSessionID == "live-parent")
        precondition(loadedParent?.messages.map(\.text) == ["原来的"], "分叉不能改父对话记录")
        precondition(loadedChild?.forkParentID == parent.id)
        precondition(loadedChild?.messages.map(\.text) == ["原来的", "回复"])
        precondition(loadedChild?.claudeSessionID == nil)
        precondition(loadedChild?.forkChildSessionID == "live-child")
        print("PASS: 落盘后父对话不变，子对话带父链接和截断记录")
    }
    #endif

    static func sample(kind: AgentKind, title: String, session: String?) -> ConversationItem {
        var item = ConversationItem(hostID: UUID(), projectID: UUID(), title: title, agentKind: kind)
        item.claudeSessionID = session
        item.magpieModelID = "model-a"
        item.messages = [StoredChatMessage(from: user("已有", id: "stored"))]
        return item
    }

    static func user(_ text: String, id: String?) -> ChatMessage {
        var message = ChatMessage(role: .user, text: text)
        message.claudeUserMessageID = id
        return message
    }
}
