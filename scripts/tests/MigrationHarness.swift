import Foundation

/// 用一份手写的旧 tree.json（正文还嵌在对话里，并且故意缺了后来才加的可选键）验证拆文件迁移。
@main
struct MigrationHarness {
    static func main() async throws {
        try await run()
    }

    private static let hostID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private static let projectID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
    private static let richID = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
    private static let minimalID = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!

    @MainActor
    private static func run() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("kingagent-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostsData = Data(hostsJSON.utf8)
        let treeData = Data(treeJSON.utf8)
        try hostsData.write(to: root.appendingPathComponent("hosts.json"))
        try treeData.write(to: root.appendingPathComponent("tree.json"))

        var original = try JSONDecoder().decode(TreeFile.self, from: treeData)
        let originalHosts = try JSONDecoder().decode([HostProfile].self, from: hostsData)
        precondition(original.conversations.count == 2)
        precondition(original.conversations.allSatisfy {
            $0.permissionMode == nil && $0.effectivePermissionMode == .fullAccess
        })
        precondition(original.conversations[0].id == richID)
        precondition(original.conversations[0].hostID == hostID)
        precondition(original.conversations[0].projectID == projectID)
        precondition(original.conversations[0].messages.contains { $0.text.contains("LEGACY_BODY_TOKEN") })
        precondition(original.conversations[1].id == minimalID)
        precondition(original.conversations[1].messages.contains { $0.text == "LEGACY_MINIMAL_TOKEN" })

        original.conversations[0].modelID = "claude-sonnet-4-6"
        original.conversations[0].magpieModelID = nil
        let store = HostStore(directory: root)
        try require(store.saveError == nil, "迁移不应报错：\(store.saveError ?? "")")
        try require(store.hosts == originalHosts, "主机在迁移后变了")
        try require(store.projects == original.projects, "项目在迁移后变了")
        try sameConversations(store.conversations, original.conversations, "内存中的对话没有原样保留")

        let premigration = root
            .appendingPathComponent("backups/premigration", isDirectory: true)
        let backedTree = try Data(contentsOf: premigration.appendingPathComponent("tree.json"))
        let backedHosts = try Data(contentsOf: premigration.appendingPathComponent("hosts.json"))
        try require(backedTree == treeData, "旧 tree.json 的备份不是原文")
        try require(backedHosts == hostsData, "旧 hosts.json 的备份不是原文")

        let strippedData = try Data(contentsOf: root.appendingPathComponent("tree.json"))
        let stripped = try JSONDecoder().decode(TreeFile.self, from: strippedData)
        try require(stripped.conversations.allSatisfy { $0.messages.isEmpty && $0.subagents == nil && $0.recap == nil },
                    "拆分后的 tree.json 仍带着正文")
        let strippedText = String(decoding: strippedData, as: UTF8.self)
        try require(strippedText.contains("\"modelID\""), "已迁移的模型应使用 modelID 保存")
        try require(!strippedText.contains("\"magpieModelID\""), "已迁移的模型仍使用旧字段")
        try require(!strippedText.contains("LEGACY_BODY_TOKEN"), "正文仍写在 tree.json")
        try require(!strippedText.contains("LEGACY_SUBAGENT_TOKEN"), "子代理正文仍写在 tree.json")
        try require(stripped.conversations.first { $0.id == richID }?.claudeSessionID == "claude-session-1",
                    "session id 应该留在目录树里")

        let transcriptURL = root
            .appendingPathComponent("transcripts", isDirectory: true)
            .appendingPathComponent("\(richID.uuidString).json")
        let transcriptText = try String(contentsOf: transcriptURL, encoding: .utf8)
        try require(transcriptText.contains("LEGACY_BODY_TOKEN"), "富对话正文没有进独立文件")
        try require(transcriptText.contains("LEGACY_SUBAGENT_TOKEN"), "子代理正文没有进独立文件")
        try require(transcriptText.contains("LEGACY_RECAP_TOKEN"), "摘要没有进独立文件")

        let reloaded = HostStore(directory: root)
        try require(reloaded.saveError == nil, "第二次打开不应报错：\(reloaded.saveError ?? "")")
        try sameConversations(reloaded.conversations, original.conversations, "从拆分后的文件读回的对话和原文不一致")
        try require(reloaded.hosts == originalHosts, "第二次打开主机不一致")
        print("PASS: 旧 tree.json 无损拆成按对话正文，原文件留在 premigration")
        var legacy = original.conversations[0]
        legacy.agentKind = .grok
        legacy.modelID = nil
        legacy.magpieModelID = "magpie/grok-4.7"
        legacy.migrateModelSelection()
        try require(legacy.modelID == "grok-4.7" && legacy.magpieModelID == nil, "Grok 的旧模型应移除路由前缀")
        legacy.modelID = nil
        legacy.magpieModelID = "old-provider/model"
        legacy.migrateModelSelection()
        try require(legacy.modelID == nil && legacy.magpieModelID == "old-provider/model", "未知旧模型应保留到用户重新选择")
        legacy.modelID = "magpie/provider/native"
        legacy.migrateModelSelection()
        try require(legacy.modelID == "magpie/provider/native" && legacy.magpieModelID == nil, "原生模型 ID 应原样保存")
        print("PASS: 模型 ID 向后兼容，未知旧 ID 等待重新选择")

        TranscriptArchive.backupMinInterval = 0
        var edited = try required(store.conversation(id: richID), "找不到富对话")
        edited.messages[0].text = "EDITED_TOKEN"
        store.updateConversation(edited, immediate: true)
        store.flushPendingSave()
        try require(store.saveError == nil, "编辑后保存失败：\(store.saveError ?? "")")
        let once = try String(contentsOf: transcriptURL, encoding: .utf8)
        let treeOnce = try String(contentsOf: root.appendingPathComponent("tree.json"), encoding: .utf8)
        try require(once.contains("EDITED_TOKEN"), "新正文没有写入对话文件")
        try require(!treeOnce.contains("EDITED_TOKEN"), "新正文写进了 tree.json")

        edited.messages[0].text = "EDITED_TOKEN_2"
        store.updateConversation(edited, immediate: true)
        store.flushPendingSave()
        let backups = root.appendingPathComponent("backups", isDirectory: true)
        try require(FileManager.default.fileExists(atPath: backups.appendingPathComponent("tree.json.1").path),
                    "缺少 tree.json.1")
        try require(FileManager.default.fileExists(atPath: backups.appendingPathComponent("tree.json.2").path),
                    "缺少 tree.json.2")
        try require(FileManager.default.fileExists(atPath: backups.appendingPathComponent("hosts.json.1").path),
                    "缺少 hosts.json.1")
        let transcriptBackup = backups
            .appendingPathComponent("transcripts", isDirectory: true)
            .appendingPathComponent("\(richID.uuidString).json.1")
        try require(FileManager.default.fileExists(atPath: transcriptBackup.path), "缺少对话正文的轮转备份")
        print("PASS: 连续保存会轮转 hosts、tree 和对话正文")

        let exported = try required(store.conversation(id: richID), "导出前对话丢失")
        let markdown = ConversationExport.markdown(exported)
        try require(markdown.contains("EDITED_TOKEN_2"), "Markdown 导出缺少正文")
        try require(markdown.contains("LEGACY_SUBAGENT_TOKEN"), "Markdown 导出缺少子代理")
        try require(markdown.contains("LEGACY_RECAP_TOKEN"), "Markdown 导出缺少摘要")
        let json = try ConversationExport.jsonData(exported)
        let decoded = try JSONDecoder().decode(ConversationItem.self, from: json)
        try require(decoded.messages == exported.messages, "JSON 导出的消息和内存不一致")
        try require(decoded.subagents == exported.subagents, "JSON 导出的子代理和内存不一致")
        try require(decoded.claudeSessionID == exported.claudeSessionID, "JSON 导出丢掉了 session id")
        print("PASS: Markdown / JSON 导出包含正文和子代理")

        for kind in AgentKind.allCases {
            var conversation = store.createConversation(hostID: hostID, projectID: projectID, agentKind: kind)
            precondition(conversation.permissionMode == nil)
            precondition(conversation.effectivePermissionMode == .fullAccess)
            conversation.permissionMode = .autoAcceptEdits
            store.updateConversation(conversation)
            store.flushPendingSave()
            let persisted = HostStore(directory: root).conversation(id: conversation.id)
            precondition(persisted?.permissionMode == .autoAcceptEdits)
            precondition(persisted?.effectivePermissionMode == .autoAcceptEdits)
        }
        let legacyAuto = """
        {"id":"66666666-6666-4666-8666-666666666666","hostID":"11111111-1111-4111-8111-111111111111","projectID":"22222222-2222-4222-8222-222222222222","title":"旧自动","agentKind":"codex","createdAt":0,"updatedAt":0,"permissionMode":"auto","messages":[]}
        """
        let migrated = try JSONDecoder().decode(ConversationItem.self, from: Data(legacyAuto.utf8))
        precondition(migrated.permissionMode == .autoAcceptEdits)
        precondition(migrated.effectivePermissionMode == .autoAcceptEdits)
        let rewritten = String(decoding: try JSONEncoder().encode(migrated), as: UTF8.self)
        precondition(rewritten.contains("\"permissionMode\":\"auto-accept-edits\""))
        precondition(!rewritten.contains("\"permissionMode\":\"auto\""))
        let missing = """
        {"id":"77777777-7777-4777-8777-777777777777","hostID":"11111111-1111-4111-8111-111111111111","projectID":"22222222-2222-4222-8222-222222222222","title":"缺字段","agentKind":"claude","createdAt":0,"updatedAt":0,"messages":[]}
        """
        let omitted = try JSONDecoder().decode(ConversationItem.self, from: Data(missing.utf8))
        precondition(omitted.permissionMode == nil && omitted.effectivePermissionMode == .fullAccess)
        print("PASS: 旧对话和新对话默认完全访问，所选权限可重新读回，旧「自动」迁到自动接受编辑")

        let transcriptsPath = root.appendingPathComponent("transcripts", isDirectory: true).path
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: transcriptsPath)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: transcriptsPath)
        edited.messages[0].text = "SHOULD_STAY_IN_MEMORY"
        store.updateConversation(edited, immediate: true)
        store.flushPendingSave()
        try require(store.saveError != nil, "目录不可写时应该把错误留在界面上")
        try require(store.conversation(id: richID)?.messages.first?.text == "SHOULD_STAY_IN_MEMORY",
                    "保存失败把内存里的新正文弄丢了")
        let premigrationStill = try Data(contentsOf: premigration.appendingPathComponent("tree.json"))
        try require(premigrationStill == treeData, "失败的保存改写了迁移前的原件")
        print("PASS: 保存失败会显示错误，并且不改内存、不改迁移前备份")

        let brokenRoot = root.appendingPathComponent("broken", isDirectory: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        try FileManager.default.createDirectory(at: brokenRoot, withIntermediateDirectories: true)
        let brokenHosts = brokenRoot.appendingPathComponent("hosts.json")
        try Data("{".utf8).write(to: brokenHosts)
        let broken = HostStore(directory: brokenRoot)
        try require(broken.saveError != nil, "损坏的 hosts.json 应该报错而不是当成空列表")
        try require(broken.hosts.isEmpty, "损坏文件不应该被种进默认主机")
        let brokenBytes = try Data(contentsOf: brokenHosts)
        try require(brokenBytes == Data("{".utf8), "读失败时不应覆盖损坏文件")
        print("PASS: 读失败不覆盖原文件，也不种默认数据")
    }

    private struct TreeFile: Codable {
        var projects: [ProjectItem]
        var conversations: [ConversationItem]
    }

    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() {
            throw Failure(message)
        }
    }

    private static func required<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw Failure(message) }
        return value
    }

    private static func sameConversations(
        _ actual: [ConversationItem],
        _ expected: [ConversationItem],
        _ message: String
    ) throws {
        guard actual != expected else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let left = String(decoding: try encoder.encode(expected), as: UTF8.self)
        let right = String(decoding: try encoder.encode(actual), as: UTF8.self)
        throw Failure("\(message)\n--- 原文 ---\n\(left)\n--- 实际 ---\n\(right)")
    }

    private struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    private static let hostsJSON = """
    [
      {
        "id": "11111111-1111-4111-8111-111111111111",
        "name": "旧主机",
        "host": "10.0.0.8",
        "user": "dev",
        "port": 22,
        "identityFile": "~/.ssh/id_ed25519",
        "remotePath": "~/src/demo",
        "notes": "迁移样本",
        "sshConfigAlias": "devbox",
        "remoteOS": "macOS",
        "environment": "HTTPS_PROXY=http://127.0.0.1:9"
      }
    ]
    """

    private static let treeJSON = """
    {
      "projects": [
        {
          "id": "22222222-2222-4222-8222-222222222222",
          "hostID": "11111111-1111-4111-8111-111111111111",
          "name": "Demo",
          "remotePath": "~/src/demo",
          "createdAt": 750000000
        }
      ],
      "conversations": [
        {
          "id": "33333333-3333-4333-8333-333333333333",
          "hostID": "11111111-1111-4111-8111-111111111111",
          "projectID": "22222222-2222-4222-8222-222222222222",
          "title": "富对话",
          "agentKind": "claude",
          "createdAt": 750000000,
          "updatedAt": 750000100,
          "magpieModelID": "magpie/claude-sonnet-4-6",
          "thinkingEffort": "high",
          "claudeSessionID": "claude-session-1",
          "grokSessionID": "grok-session-1",
          "recap": "LEGACY_RECAP_TOKEN",
          "recapUpdatedAt": 750000080,
          "messages": [
            {
              "role": "user",
              "text": "请看 LEGACY_BODY_TOKEN",
              "thinking": "",
              "isError": false,
              "isTip": false,
              "toolName": "",
              "toolInput": "",
              "toolOutput": "",
              "toolCalls": [],
              "imageCount": 2,
              "createdAt": 750000050,
              "claudeUserMessageID": "user-msg-1",
              "claudeRewindAnchor": "anchor-1"
            },
            {
              "role": "assistant",
              "text": "结案陈词",
              "thinking": "先看目录",
              "isError": false,
              "isTip": false,
              "isNotice": false,
              "toolName": "bash",
              "toolInput": "{\\"command\\":\\"ls\\"}",
              "toolOutput": "README.md",
              "toolCalls": [
                {
                  "name": "bash",
                  "input": "{\\"command\\":\\"ls\\"}",
                  "output": "README.md",
                  "imageCount": 1
                }
              ],
              "imageCount": 0,
              "turnStartedAt": 750000060,
              "turnFinishedAt": 750000090
            },
            {
              "role": "subagent",
              "text": "",
              "thinking": "",
              "isError": false,
              "isTip": false,
              "toolName": "",
              "toolInput": "",
              "toolOutput": "",
              "toolCalls": [],
              "imageCount": 0,
              "subagent": {
                "runID": "55555555-5555-4555-8555-555555555555",
                "name": "探路",
                "status": "done"
              }
            }
          ],
          "subagents": [
            {
              "id": "55555555-5555-4555-8555-555555555555",
              "toolUseID": "toolu_1",
              "name": "探路",
              "subagentType": "explore",
              "prompt": "看看仓库",
              "status": "done",
              "startedAt": 750000070,
              "finishedAt": 750000095,
              "messages": [
                {
                  "role": "assistant",
                  "text": "LEGACY_SUBAGENT_TOKEN",
                  "thinking": "",
                  "isError": false,
                  "isTip": false,
                  "toolName": "",
                  "toolInput": "",
                  "toolOutput": "",
                  "toolCalls": [],
                  "imageCount": 0
                }
              ]
            }
          ]
        },
        {
          "id": "44444444-4444-4444-8444-444444444444",
          "hostID": "11111111-1111-4111-8111-111111111111",
          "projectID": "22222222-2222-4222-8222-222222222222",
          "title": "只有旧字段",
          "agentKind": "grok",
          "createdAt": 750000000,
          "updatedAt": 750000100,
          "messages": [
            {
              "role": "user",
              "text": "LEGACY_MINIMAL_TOKEN",
              "thinking": "",
              "isError": false,
              "isTip": false,
              "toolName": "bash",
              "toolInput": "pwd",
              "toolOutput": "/tmp",
              "toolCalls": [],
              "imageCount": 0
            }
          ]
        }
      ]
    }
    """
}
