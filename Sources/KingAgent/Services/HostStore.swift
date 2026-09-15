import Foundation
import Combine

@MainActor
final class HostStore: ObservableObject {
    private let hostsURL: URL
    private let treeURL: URL

    @Published var hosts: [HostProfile] = []
    @Published var projects: [ProjectItem] = []
    @Published var conversations: [ConversationItem] = []

    /// Sidebar expansion state
    @Published var expandedHostIDs: Set<UUID> = []
    @Published var expandedProjectIDs: Set<UUID> = []

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("KingAgent", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        hostsURL = dir.appendingPathComponent("hosts.json")
        treeURL = dir.appendingPathComponent("tree.json")
        load()
        if hosts.isEmpty {
            let local = HostProfile(
                name: "本机自连",
                host: "127.0.0.1",
                user: NSUserName(),
                identityFile: "~/.ssh/id_rsa",
                remotePath: "~/Source/KingAgent",
                agentKind: .claude,
                notes: "密钥已配置，便于先跑通链路"
            )
            hosts = [local]
            let project = ProjectItem(hostID: local.id, name: "KingAgent", remotePath: "~/Source/KingAgent")
            projects = [project]
            conversations = [
                ConversationItem(
                    hostID: local.id,
                    projectID: project.id,
                    title: "新对话",
                    agentKind: local.agentKind
                ),
            ]
            expandedHostIDs = [local.id]
            expandedProjectIDs = [project.id]
            save()
        }
    }

    // MARK: - Load / Save

    func load() {
        if let data = try? Data(contentsOf: hostsURL),
           let list = try? JSONDecoder().decode([HostProfile].self, from: data) {
            hosts = list
        }
        struct Tree: Codable {
            var projects: [ProjectItem]
            var conversations: [ConversationItem]
        }
        if let data = try? Data(contentsOf: treeURL),
           let tree = try? JSONDecoder().decode(Tree.self, from: data) {
            projects = tree.projects
            conversations = tree.conversations
        }
    }

    func save() {
        if let data = try? JSONEncoder().encode(hosts) {
            try? data.write(to: hostsURL, options: .atomic)
        }
        struct Tree: Codable {
            var projects: [ProjectItem]
            var conversations: [ConversationItem]
        }
        if let data = try? JSONEncoder().encode(Tree(projects: projects, conversations: conversations)) {
            try? data.write(to: treeURL, options: .atomic)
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
        projects.removeAll { $0.hostID == id }
        conversations.removeAll { $0.hostID == id || projectIDs.contains($0.projectID) }
        expandedHostIDs.remove(id)
        expandedProjectIDs.subtract(projectIDs)
        save()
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
        guard let project = projects.first(where: { $0.id == id }) else { return }
        projects.removeAll { $0.id == id }
        conversations.removeAll { $0.projectID == id }
        expandedProjectIDs.remove(id)
        _ = project
        save()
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
        let item = ConversationItem(
            hostID: hostID,
            projectID: projectID,
            title: title,
            agentKind: agentKind
        )
        conversations.append(item)
        expandedHostIDs.insert(hostID)
        expandedProjectIDs.insert(projectID)
        save()
        return item
    }

    func updateConversation(_ item: ConversationItem) {
        guard let idx = conversations.firstIndex(where: { $0.id == item.id }) else { return }
        var next = item
        let old = conversations[idx]
        // Sidebar order is driven by updatedAt; only re-stamp on real content
        // changes so switch-away persists / claudeSessionID syncs don't reorder.
        if next.messages == old.messages && next.title == old.title {
            next.updatedAt = old.updatedAt
        } else {
            next.updatedAt = Date()
        }
        conversations[idx] = next
        save()
    }

    func removeConversation(id: UUID) {
        conversations.removeAll { $0.id == id }
        save()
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
