import Foundation

/// Sidebar order stays put while a conversation streams. No remote host.
@main
struct SidebarOrderHarness {
    static func main() async {
        await MainActor.run { run() }
        print("SIDEBAR ORDER HARNESS PASSED")
    }

    @MainActor
    static func run() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("kingagent-sidebar-order-\(UUID().uuidString)", isDirectory: true)
        let store = HostStore(directory: root)
        let host = HostProfile(name: "测试主机", host: "127.0.0.1", user: "tester")
        store.upsert(host)
        let project = store.upsertProject(
            ProjectItem(hostID: host.id, name: "测试项目", remotePath: "~/work")
        )
        let older = store.createConversation(
            hostID: host.id, projectID: project.id, agentKind: .claude, title: "较早"
        )
        let newer = store.createConversation(
            hostID: host.id, projectID: project.id, agentKind: .claude, title: "较新"
        )
        setUpdatedAt(older.id, Date(timeIntervalSince1970: 100), store)
        setUpdatedAt(newer.id, Date(timeIntervalSince1970: 200), store)
        precondition(order(store, project.id) == [newer.id, older.id], "较新的对话应排在前面")

        let started = Date(timeIntervalSince1970: 150)
        var streaming = required(store.conversation(id: older.id))
        streaming.messages = [
            storedUser("你好"),
            storedAssistant("嗯", started: started, finished: nil),
        ]
        store.updateConversation(streaming)
        precondition(order(store, project.id) == [newer.id, older.id], "流式落盘不应把对话顶上去")
        precondition(
            store.conversation(id: older.id)?.updatedAt == Date(timeIntervalSince1970: 100),
            "流式落盘不应改 updatedAt"
        )
        precondition(store.conversation(id: older.id)?.messages.last?.text == "嗯", "流式正文要写入")

        streaming.messages[1].text = "嗯，继续"
        streaming.messages[1].thinking = "想一下"
        store.updateConversation(streaming)
        precondition(order(store, project.id) == [newer.id, older.id], "后续 token 也不应改顺序")
        precondition(store.conversation(id: older.id)?.updatedAt == Date(timeIntervalSince1970: 100))
        precondition(store.conversation(id: older.id)?.messages.last?.text == "嗯，继续")
        precondition(store.conversation(id: older.id)?.messages.last?.thinking == "想一下")

        streaming.claudeSessionID = "sess-1"
        store.updateConversation(streaming)
        precondition(order(store, project.id) == [newer.id, older.id], "同步 session id 不应改顺序")
        precondition(store.conversation(id: older.id)?.claudeSessionID == "sess-1")
        precondition(store.conversation(id: older.id)?.updatedAt == Date(timeIntervalSince1970: 100))

        streaming.messages.append(storedUser("下一问"))
        store.updateConversation(streaming)
        precondition(order(store, project.id) == [newer.id, older.id], "延迟写入的用户消息不应再顶一次")
        precondition(store.conversation(id: older.id)?.messages.contains(where: { $0.text == "下一问" }) == true)

        var settled = required(store.conversation(id: older.id))
        settled.messages[1].turnFinishedAt = Date(timeIntervalSince1970: 180)
        store.updateConversation(settled)
        precondition(order(store, project.id) == [newer.id, older.id], "回合结束不应把对话顶上去")
        precondition(store.conversation(id: older.id)?.messages[1].turnFinishedAt != nil)

        settled.title = "改名"
        store.updateConversation(settled)
        precondition(order(store, project.id) == [newer.id, older.id], "经 updateConversation 改标题不应重排")
        precondition(store.conversation(id: older.id)?.title == "改名")

        settled.messages.removeLast()
        store.updateConversation(settled)
        precondition(order(store, project.id) == [newer.id, older.id], "删消息也不应在落盘时重排")
        precondition(store.conversation(id: older.id)?.messages.count == 2)

        store.bringConversationToFront(id: older.id)
        let stamped = required(store.conversation(id: older.id)).updatedAt
        precondition(stamped > Date(timeIntervalSince1970: 200), "发送应把 updatedAt 推到最新")
        precondition(order(store, project.id) == [older.id, newer.id], "发送应把对话顶到前面")

        setUpdatedAt(newer.id, stamped.addingTimeInterval(10), store)
        precondition(order(store, project.id) == [newer.id, older.id])
        var more = required(store.conversation(id: older.id))
        more.messages[1].text = "还在输出"
        store.updateConversation(more)
        precondition(order(store, project.id) == [newer.id, older.id], "别的对话更新之后，流式输出不能再抢回第一")
        precondition(store.conversation(id: older.id)?.updatedAt == stamped, "流式落盘必须留住发送时的时间")
        precondition(store.conversation(id: older.id)?.messages[1].text == "还在输出")
        print("PASS: 流式输出不改变侧边栏顺序，发送才把对话顶上去")
    }

    @MainActor
    static func setUpdatedAt(_ id: UUID, _ date: Date, _ store: HostStore) {
        guard let idx = store.conversations.firstIndex(where: { $0.id == id }) else {
            preconditionFailure("找不到对话")
        }
        var item = store.conversations[idx]
        item.updatedAt = date
        store.conversations[idx] = item
    }

    @MainActor
    static func order(_ store: HostStore, _ projectID: UUID) -> [UUID] {
        store.conversations(projectID: projectID).map(\.id)
    }

    static func required<T>(_ value: T?) -> T {
        guard let value else { preconditionFailure("找不到对话") }
        return value
    }

    static func storedUser(_ text: String) -> StoredChatMessage {
        StoredChatMessage(from: ChatMessage(role: .user, text: text))
    }

    static func storedAssistant(_ text: String, started: Date?, finished: Date?) -> StoredChatMessage {
        var message = ChatMessage(role: .assistant, text: text)
        message.turnStartedAt = started
        message.turnFinishedAt = finished
        return StoredChatMessage(from: message)
    }
}
