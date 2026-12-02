import Foundation

/// 磁盘上的一份对话正文。`tree.json` 只留侧边栏需要的元数据，消息、子代理和摘要放这里。
struct ConversationTranscript: Codable, Equatable, Sendable {
    var messages: [StoredChatMessage]
    var subagents: [StoredSubagentRun]?
    var recap: String?
    var recapUpdatedAt: Date?
}

enum StoreError: LocalizedError {
    case unreadable(String, Error)
    case migrationMismatch(UUID)

    var errorDescription: String? {
        switch self {
        case .unreadable(let name, let error):
            return "无法读取 \(name)：\(error.localizedDescription)"
        case .migrationMismatch(let id):
            return "迁移对话 \(id.uuidString) 时校验失败，已保留原文件"
        }
    }
}

/// 主机、项目树和按对话拆开的正文。写入在调用方的队列上串行执行，单文件先写临时文件再替换。
enum TranscriptArchive {
    struct Snapshot: Sendable {
        var generation: Int
        var root: URL
        var hosts: [HostProfile]
        var projects: [ProjectItem]
        var conversations: [ConversationItem]
        var transcripts: [UUID: ConversationTranscript]
        var removedTranscriptIDs: [UUID]
        var dirtyTranscriptIDs: Set<UUID>
    }

    struct Loaded: Sendable {
        var hosts: [HostProfile]
        var projects: [ProjectItem]
        var conversations: [ConversationItem]
    }

    /// 两次正文备份至少间隔这么久，避免流式输出把整份记录每秒复制一遍。
    nonisolated(unsafe) static var backupMinInterval: TimeInterval = 60
    static let metadataBackupSlots = 5
    static let transcriptBackupSlots = 3

    private static let writeQueue = DispatchQueue(label: "kingagent.store.write")
    private static let gate = NSLock()
    nonisolated(unsafe) private static var newestGeneration = 0

    enum CommitResult: Sendable {
        case applied
        case skipped
    }

    static func hostsURL(_ root: URL) -> URL { root.appendingPathComponent("hosts.json") }
    static func treeURL(_ root: URL) -> URL { root.appendingPathComponent("tree.json") }
    static func transcriptsDirectory(_ root: URL) -> URL {
        root.appendingPathComponent("transcripts", isDirectory: true)
    }
    static func transcriptURL(_ root: URL, id: UUID) -> URL {
        transcriptsDirectory(root).appendingPathComponent("\(id.uuidString).json")
    }
    static func backupDirectory(_ root: URL) -> URL {
        root.appendingPathComponent("backups", isDirectory: true)
    }
    static func premigrationDirectory(_ root: URL) -> URL {
        backupDirectory(root).appendingPathComponent("premigration", isDirectory: true)
    }

    static func hasBody(_ conversation: ConversationItem) -> Bool {
        !conversation.messages.isEmpty
            || conversation.subagents?.isEmpty == false
            || !(conversation.recap ?? "").isEmpty
    }

    static func strip(_ conversation: ConversationItem) -> ConversationItem {
        var copy = conversation
        copy.messages = []
        copy.subagents = nil
        copy.recap = nil
        copy.recapUpdatedAt = nil
        return copy
    }

    static func load(root: URL) throws -> Loaded {
        let hosts = try readHosts(root: root)
        let tree = try readTree(root: root)
        var conversations = tree.conversations
        for index in conversations.indices {
            conversations[index].migrateModelSelection()
        }
        let embedded = conversations.contains(where: hasBody)
        if embedded {
            // 旧 tree.json 里还嵌着正文。迁移完成前以它为准，避免半成品正文文件盖掉原文。
            try migrate(root: root, projects: tree.projects, conversations: conversations)
        } else {
            for index in conversations.indices {
                let url = transcriptURL(root, id: conversations[index].id)
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                let file = try readTranscript(at: url)
                conversations[index].messages = file.messages
                conversations[index].subagents = file.subagents
                conversations[index].recap = file.recap
                conversations[index].recapUpdatedAt = file.recapUpdatedAt
            }
        }
        return Loaded(hosts: hosts, projects: tree.projects, conversations: conversations)
    }

    /// 把仍嵌在 `tree.json` 里的正文拆出去。校验不过就抛出，原文件保持不动。
    static func migrate(root: URL, projects: [ProjectItem], conversations: [ConversationItem]) throws {
        try preservePremigrationCopies(root: root)
        let encoder = JSONEncoder()
        for conversation in conversations where hasBody(conversation) {
            let file = ConversationTranscript(
                messages: conversation.messages,
                subagents: conversation.subagents,
                recap: conversation.recap,
                recapUpdatedAt: conversation.recapUpdatedAt
            )
            let data = try encoder.encode(file)
            let url = transcriptURL(root, id: conversation.id)
            try atomicWrite(data, to: url)
            let roundTrip = try readTranscript(at: url)
            guard roundTrip == file else { throw StoreError.migrationMismatch(conversation.id) }
        }
        let tree = TreeFile(projects: projects, conversations: conversations.map(strip))
        try atomicWrite(try encoder.encode(tree), to: treeURL(root))
    }

    static func commit(_ snapshot: Snapshot) throws -> CommitResult {
        var result = CommitResult.skipped
        var thrown: Error?
        writeQueue.sync {
            gate.lock()
            if snapshot.generation < newestGeneration {
                gate.unlock()
                result = .skipped
                return
            }
            newestGeneration = snapshot.generation
            gate.unlock()
            do {
                try write(snapshot)
                result = .applied
            } catch {
                thrown = error
            }
        }
        if let thrown { throw thrown }
        return result
    }

    private struct TreeFile: Codable {
        var projects: [ProjectItem]
        var conversations: [ConversationItem]
    }

    private static func write(_ snapshot: Snapshot) throws {
        let root = snapshot.root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // 正文先落盘，再改 tree.json。中途退出时，要么还是旧的整文件，要么正文已经是新的。
        for id in snapshot.removedTranscriptIDs {
            try deleteTranscript(root: root, id: id)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for (id, transcript) in snapshot.transcripts {
            let url = transcriptURL(root, id: id)
            try rotateBackup(of: url, root: root, slots: transcriptBackupSlots, inTranscriptFolder: true)
            try atomicWrite(try encoder.encode(transcript), to: url)
        }
        try preservePremigrationCopies(root: root)
        let tree = TreeFile(projects: snapshot.projects, conversations: snapshot.conversations)
        let treeFile = treeURL(root)
        try rotateBackup(of: treeFile, root: root, slots: metadataBackupSlots, inTranscriptFolder: false)
        try atomicWrite(try encoder.encode(tree), to: treeFile)
        let hostsFile = hostsURL(root)
        try rotateBackup(of: hostsFile, root: root, slots: metadataBackupSlots, inTranscriptFolder: false)
        try atomicWrite(try encoder.encode(snapshot.hosts), to: hostsFile)
    }

    private static func readHosts(root: URL) throws -> [HostProfile] {
        let url = hostsURL(root)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode([HostProfile].self, from: data)
        } catch {
            throw StoreError.unreadable("hosts.json", error)
        }
    }

    private static func readTree(root: URL) throws -> TreeFile {
        let url = treeURL(root)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return TreeFile(projects: [], conversations: [])
        }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(TreeFile.self, from: data)
        } catch {
            throw StoreError.unreadable("tree.json", error)
        }
    }

    private static func readTranscript(at url: URL) throws -> ConversationTranscript {
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(ConversationTranscript.self, from: data)
        } catch {
            throw StoreError.unreadable(url.lastPathComponent, error)
        }
    }

    /// 只复制一次。之后的保存会轮转 `backups/`，不会盖掉这次留下的旧文件。
    private static func preservePremigrationCopies(root: URL) throws {
        let fileManager = FileManager.default
        let tree = treeURL(root)
        guard fileManager.fileExists(atPath: tree.path) else { return }
        let data = try Data(contentsOf: tree)
        guard treeStillEmbedsBodies(data) else { return }
        let directory = premigrationDirectory(root)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let treeBackup = directory.appendingPathComponent("tree.json")
        if !fileManager.fileExists(atPath: treeBackup.path) {
            try fileManager.copyItem(at: tree, to: treeBackup)
        }
        let hosts = hostsURL(root)
        let hostsBackup = directory.appendingPathComponent("hosts.json")
        if fileManager.fileExists(atPath: hosts.path), !fileManager.fileExists(atPath: hostsBackup.path) {
            try fileManager.copyItem(at: hosts, to: hostsBackup)
        }
    }

    /// 不靠完整解码：正文被拆走之后消息数组是空的，旧文件里则是非空数组。
    private static func treeStillEmbedsBodies(_ data: Data) -> Bool {
        guard let tree = try? JSONDecoder().decode(TreeFile.self, from: data) else { return false }
        return tree.conversations.contains(where: hasBody)
    }

    private static func deleteTranscript(root: URL, id: UUID) throws {
        let url = transcriptURL(root, id: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try rotateBackup(of: url, root: root, slots: transcriptBackupSlots, inTranscriptFolder: true)
        try FileManager.default.removeItem(at: url)
    }

    private static func rotateBackup(of url: URL, root: URL, slots: Int, inTranscriptFolder: Bool) throws {
        let fileManager = FileManager.default
        guard slots > 0, fileManager.fileExists(atPath: url.path) else { return }
        let folder = inTranscriptFolder
            ? backupDirectory(root).appendingPathComponent("transcripts", isDirectory: true)
            : backupDirectory(root)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = url.lastPathComponent
        let newest = folder.appendingPathComponent("\(base).1")
        if fileManager.fileExists(atPath: newest.path),
           let modified = (try? fileManager.attributesOfItem(atPath: newest.path))?[.modificationDate] as? Date,
           Date().timeIntervalSince(modified) < backupMinInterval {
            return
        }
        let oldest = folder.appendingPathComponent("\(base).\(slots)")
        if fileManager.fileExists(atPath: oldest.path) {
            try fileManager.removeItem(at: oldest)
        }
        if slots >= 2 {
            for slot in stride(from: slots - 1, through: 1, by: -1) {
                let source = folder.appendingPathComponent("\(base).\(slot)")
                let destination = folder.appendingPathComponent("\(base).\(slot + 1)")
                guard fileManager.fileExists(atPath: source.path) else { continue }
                if fileManager.fileExists(atPath: destination.path) {
                    try fileManager.removeItem(at: destination)
                }
                try fileManager.moveItem(at: source, to: destination)
            }
        }
        try fileManager.copyItem(at: url, to: newest)
    }

    private static func atomicWrite(_ data: Data, to url: URL) throws {
        let fileManager = FileManager.default
        let directory = url.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        try data.write(to: temporary, options: .atomic)
        if fileManager.fileExists(atPath: url.path) {
            _ = try fileManager.replaceItemAt(url, withItemAt: temporary)
        } else {
            try fileManager.moveItem(at: temporary, to: url)
        }
    }
}
