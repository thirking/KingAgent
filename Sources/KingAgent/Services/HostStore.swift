import Foundation
import Combine

@MainActor
final class HostStore: ObservableObject {
    private let directory: URL

    @Published var hosts: [HostProfile] = []
    @Published var projects: [ProjectItem] = []
    @Published var conversations: [ConversationItem] = []
    /// 最近一次把数据写到磁盘失败时的说明。成功写入后清空。
    @Published var saveError: String?

    /// Sidebar expansion state
    @Published var expandedHostIDs: Set<UUID> = []
    @Published var expandedProjectIDs: Set<UUID> = []

    private var dirtyTranscriptIDs: Set<UUID> = []
    private var removedTranscriptIDs: Set<UUID> = []
    private var needsWrite = false
    private var forcedSnapshot: TranscriptArchive.Snapshot?
    private var debounceTask: Task<Void, Never>?
    private var drainTask: Task<Void, Never>?
    private var generation = 0
    private static let saveDebounce: Duration = .milliseconds(300)

    convenience init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("KingAgent", isDirectory: true)
        self.init(directory: dir)
    }

    init(directory: URL) {
        self.directory = directory
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            saveError = "无法创建数据目录：\(error.localizedDescription)"
        }
        // 空列表保持为空，不要再种「本机自连」。那条假主机会把并不存在的
        // ~/.ssh/id_rsa 和 ~/Source/KingAgent 写成已经配好，大多数人第一次连接就失败。
        // 已有文件只在 load() 里解码。读失败时 saveError 有值，这里不改写、也不删除。
        load()
    }

    // MARK: - Load / Save

    private func load() {
        do {
            let loaded = try TranscriptArchive.load(root: directory)
            hosts = loaded.hosts
            projects = loaded.projects
            conversations = loaded.conversations
        } catch {
            saveError = error.localizedDescription
        }
    }

    func save() {
        scheduleSave(immediate: false)
    }

    /// 把当前内存里的主机、目录和脏对话写完再返回。退出和测试用它，避免防抖窗口里丢数据。
    func flushPendingSave() {
        debounceTask?.cancel()
        debounceTask = nil
        needsWrite = false
        let snapshot = mergeSnapshot(forcedSnapshot, takeSnapshot())
        forcedSnapshot = nil
        do {
            let result = try TranscriptArchive.commit(snapshot)
            if result == .applied {
                saveError = nil
            }
        } catch {
            saveError = error.localizedDescription
            restore(snapshot)
        }
    }

    private func scheduleSave(immediate: Bool) {
        if immediate {
            debounceTask?.cancel()
            debounceTask = nil
            forcedSnapshot = mergeSnapshot(forcedSnapshot, takeSnapshot())
            needsWrite = false
            startDrain()
            return
        }
        needsWrite = true
        guard debounceTask == nil else { return }
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.saveDebounce)
            guard let self, !Task.isCancelled else { return }
            self.debounceTask = nil
            self.startDrain()
        }
    }

    private func startDrain() {
        guard drainTask == nil else { return }
        drainTask = Task { @MainActor [weak self] in
            await self?.drain()
        }
    }

    private func drain() async {
        while !Task.isCancelled {
            let snapshot: TranscriptArchive.Snapshot
            if let forced = forcedSnapshot {
                forcedSnapshot = nil
                snapshot = forced
            } else if needsWrite {
                needsWrite = false
                snapshot = takeSnapshot()
            } else {
                break
            }
            do {
                let result = try await Task.detached(priority: .utility) {
                    try TranscriptArchive.commit(snapshot)
                }.value
                if result == .applied, !needsWrite, forcedSnapshot == nil {
                    saveError = nil
                }
            } catch {
                saveError = error.localizedDescription
                restore(snapshot)
                break
            }
        }
        drainTask = nil
        if needsWrite || forcedSnapshot != nil {
            startDrain()
        }
    }

    private func takeSnapshot() -> TranscriptArchive.Snapshot {
        generation += 1
        let dirty = dirtyTranscriptIDs
        let removed = removedTranscriptIDs
        dirtyTranscriptIDs = []
        removedTranscriptIDs = []
        var transcripts: [UUID: ConversationTranscript] = [:]
        transcripts.reserveCapacity(dirty.count)
        for id in dirty {
            guard let conversation = conversations.first(where: { $0.id == id }) else { continue }
            transcripts[id] = ConversationTranscript(
                messages: conversation.messages,
                subagents: conversation.subagents,
                recap: conversation.recap,
                recapUpdatedAt: conversation.recapUpdatedAt
            )
        }
        return TranscriptArchive.Snapshot(
            generation: generation,
            root: directory,
            hosts: hosts,
            projects: projects,
            conversations: conversations.map(TranscriptArchive.strip),
            transcripts: transcripts,
            removedTranscriptIDs: Array(removed),
            dirtyTranscriptIDs: dirty
        )
    }

    private func restore(_ snapshot: TranscriptArchive.Snapshot) {
        dirtyTranscriptIDs.formUnion(snapshot.dirtyTranscriptIDs)
        removedTranscriptIDs.formUnion(snapshot.removedTranscriptIDs)
        for id in snapshot.transcripts.keys {
            dirtyTranscriptIDs.insert(id)
        }
    }

    private func mergeSnapshot(
        _ older: TranscriptArchive.Snapshot?,
        _ newer: TranscriptArchive.Snapshot
    ) -> TranscriptArchive.Snapshot {
        guard var base = older else { return newer }
        base.generation = newer.generation
        base.root = newer.root
        base.hosts = newer.hosts
        base.projects = newer.projects
        base.conversations = newer.conversations
        var removed = Set(base.removedTranscriptIDs)
        removed.formUnion(newer.removedTranscriptIDs)
        for (id, transcript) in newer.transcripts where !removed.contains(id) {
            base.transcripts[id] = transcript
        }
        for id in removed {
            base.transcripts.removeValue(forKey: id)
        }
        base.removedTranscriptIDs = Array(removed)
        base.dirtyTranscriptIDs.formUnion(newer.dirtyTranscriptIDs)
        base.dirtyTranscriptIDs.subtract(removed)
        return base
    }

    private func noteTranscriptChange(_ id: UUID) {
        dirtyTranscriptIDs.insert(id)
        removedTranscriptIDs.remove(id)
    }

    private func noteTranscriptRemoval<S: Sequence>(_ ids: S) where S.Element == UUID {
        for id in ids {
            removedTranscriptIDs.insert(id)
            dirtyTranscriptIDs.remove(id)
        }
    }

    // MARK: - Hosts

    func upsert(_ host: HostProfile) {
        if let idx = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[idx] = host
        } else {
            hosts.append(host)
        }
        save()
    }

    func removeHost(id: UUID) {
        hosts.removeAll { $0.id == id }
        let projectIDs = Set(projects.filter { $0.hostID == id }.map(\.id))
        let conversationIDs = conversations.filter { $0.hostID == id || projectIDs.contains($0.projectID) }.map(\.id)
        projects.removeAll { $0.hostID == id }
        conversations.removeAll { $0.hostID == id || projectIDs.contains($0.projectID) }
        expandedHostIDs.remove(id)
        expandedProjectIDs.subtract(projectIDs)
        noteTranscriptRemoval(conversationIDs)
        scheduleSave(immediate: true)
    }

    // MARK: - Projects

    func projects(hostID: UUID) -> [ProjectItem] {
        projects.filter { $0.hostID == hostID }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    @discardableResult
    func upsertProject(_ project: ProjectItem) -> ProjectItem {
        if let idx = projects.firstIndex(where: { $0.id == project.id }) {
            projects[idx] = project
        } else {
            projects.append(project)
        }
        expandedHostIDs.insert(project.hostID)
        expandedProjectIDs.insert(project.id)
        save()
        return project
    }

    func renameProject(id: UUID, name: String) {
        guard let idx = projects.firstIndex(where: { $0.id == id }) else { return }
        projects[idx].name = name
        save()
    }

    func removeProject(id: UUID) {
        guard projects.contains(where: { $0.id == id }) else { return }
        let conversationIDs = conversations.filter { $0.projectID == id }.map(\.id)
        projects.removeAll { $0.id == id }
        conversations.removeAll { $0.projectID == id }
        expandedProjectIDs.remove(id)
        noteTranscriptRemoval(conversationIDs)
        scheduleSave(immediate: true)
    }

    // MARK: - Conversations

    func conversations(projectID: UUID) -> [ConversationItem] {
        conversations
            .filter { $0.projectID == projectID }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    func conversation(id: UUID) -> ConversationItem? {
        conversations.first { $0.id == id }
    }

    @discardableResult
    func createConversation(hostID: UUID, projectID: UUID, agentKind: AgentKind, title: String = "新对话") -> ConversationItem {
        var item = ConversationItem(
            hostID: hostID,
            projectID: projectID,
            title: title,
            agentKind: agentKind
        )
        if agentKind == .codex {
            item.codexSandbox = .defaultPolicy
        }
        conversations.append(item)
        expandedHostIDs.insert(hostID)
        expandedProjectIDs.insert(projectID)
        save()
        return item
    }

    /// Forks are not blank conversations: they carry a copied transcript and fork metadata.
    /// Kept off `createConversation` so the ordinary new-chat path stays free of those fields.
    /// 正文在独立文件里。这里记下脏对话并同步写完，避免只把空壳写进 tree.json。
    @discardableResult
    func addForkedConversation(_ item: ConversationItem) -> ConversationItem {
        conversations.append(item)
        expandedHostIDs.insert(item.hostID)
        expandedProjectIDs.insert(item.projectID)
        if TranscriptArchive.hasBody(item) {
            noteTranscriptChange(item.id)
        }
        flushPendingSave()
        return item
    }

    /// Float this conversation to the top of its project. Called when the user
    /// sends, while the composer has just been cleared — not when assistant
    /// output arrives. Streaming used to restamp `updatedAt` on every persist,
    /// and that reorder re-rendered the sidebar under the caret.
    func bringConversationToFront(id: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == id }) else { return }
        var item = conversations[idx]
        item.updatedAt = Date()
        conversations[idx] = item
        scheduleSave(immediate: false)
    }

    func updateConversation(_ item: ConversationItem, immediate: Bool = false) {
        guard let idx = conversations.firstIndex(where: { $0.id == item.id }) else { return }
        var next = item
        let old = conversations[idx]
        // Sidebar order is `updatedAt`. Never restamp it here: a streaming persist
        // rewrites the open turn on every flush, and a delayed save of the user
        // row would otherwise jump the list while the next draft is being typed.
        // Send time is recorded by `bringConversationToFront`. Switch-away
        // persists and session-id syncs stay put for the same reason.
        next.updatedAt = old.updatedAt
        if next.messages != old.messages
            || next.subagents != old.subagents
            || next.recap != old.recap
            || next.recapUpdatedAt != old.recapUpdatedAt {
            noteTranscriptChange(next.id)
        }
        conversations[idx] = next
        scheduleSave(immediate: immediate)
    }

    func removeConversation(id: UUID) {
        conversations.removeAll { $0.id == id }
        noteTranscriptRemoval([id])
        scheduleSave(immediate: true)
    }

    func renameConversation(id: UUID, title: String) {
        guard let idx = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[idx].title = title
        save()
    }

    func host(id: UUID) -> HostProfile? {
        hosts.first { $0.id == id }
    }

    func project(id: UUID) -> ProjectItem? {
        projects.first { $0.id == id }
    }
}
