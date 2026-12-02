import SwiftUI

/// Shown while `HostStore.hosts` is empty. Nothing is written until the project
/// step finishes, so cancelling or quitting leaves an existing `hosts.json` untouched.
struct FirstRunSetupView: View {
    @ObservedObject var store: HostStore
    @StateObject private var model = FirstRunModel()

    var body: some View {
        ScrollView {
            Group {
                if !model.optionsReady {
                    ProgressView()
                        .controlSize(.regular)
                        .frame(maxWidth: .infinity, minHeight: 280)
                } else if model.step == .project, let profile = model.verifiedProfile {
                    FirstRunProjectStep(profile: profile, store: store) {
                        model.step = .connect
                    }
                } else {
                    connectionStep
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, HeaderView.titleBarHeight + 24)
            .padding(.bottom, 32)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { model.loadLocalOptionsIfNeeded() }
        .onChange(of: model.aliasChoice) { previous, choice in
            model.applyAliasFields(previous: previous, choice: choice)
        }
        .onChange(of: model.draftToken) { _, _ in
            model.invalidateVerification()
        }
    }

    private var connectionStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("第 1 步，共 2 步")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("连接一台主机")
                    .font(.title2.weight(.semibold))
                Text("通过 SSH 使用远端已经安装的 Claude Code、Grok 或 Codex。先测通连接，再选项目目录。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            sourceSection
            nameField
            hostField
            userAndPort
            identitySection
            if model.selectedAlias != nil {
                Text("主机、用户、端口和密钥由这个 Host 别名决定，上面的地址只用于显示。要自己填，请把连接方式改成「手动填写」。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            testRow
            if model.testError != nil || (model.verifiedProfile != nil && model.cliCheck != nil) {
                resultPanel
            }

            HStack {
                Spacer()
                Button("创建第一个项目") { model.beginProjectStep() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canContinue)
                    .help(model.canContinue ? "选择项目目录" : "先测试连接")
            }
        }
    }

    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(model.configHosts.isEmpty ? "本机 SSH" : "连接方式")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("重新读取") { model.reloadLocalOptions() }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help("重新读取 ~/.ssh 里的私钥和 config")
            }

            if model.configHosts.isEmpty {
                Text("没有从 ~/.ssh/config 读到具体的 Host 别名。填写下面的地址，或先在那个文件里写好再重新读取。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Picker("连接方式", selection: $model.aliasChoice) {
                    Text("手动填写").tag("")
                    ForEach(model.configHosts) { entry in
                        Text("\(entry.alias) · \(entry.user)@\(entry.hostName)")
                            .tag(entry.alias)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var nameField: some View {
        setupLabel("名称") {
            TextField("名称", text: $model.name, prompt: Text("可选，默认用别名或用户@主机"))
                .textFieldStyle(.roundedBorder)
        }
    }

    private var hostField: some View {
        setupLabel("主机 / IP") {
            TextField("主机", text: $model.host, prompt: Text("192.168.1.10 或 example.com"))
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .disabled(model.selectedAlias != nil)
        }
    }

    private var userAndPort: some View {
        HStack(alignment: .top, spacing: 12) {
            setupLabel("用户") {
                TextField("用户", text: $model.user)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .disabled(model.selectedAlias != nil)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            setupLabel("端口") {
                TextField("端口", value: $model.port, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 96)
                    .disabled(model.selectedAlias != nil)
            }
        }
    }

    @ViewBuilder
    private var identitySection: some View {
        if model.selectedAlias == nil {
            setupLabel("私钥") {
                Picker("私钥", selection: $model.identityFile) {
                    Text("不指定，使用 ssh-agent").tag("")
                    if !model.identityFile.isEmpty,
                       !model.keys.contains(where: { $0.path == model.identityFile }) {
                        Text((model.identityFile as NSString).lastPathComponent)
                            .tag(model.identityFile)
                    }
                    ForEach(model.keys) { key in
                        Text(key.filename).tag(key.path)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(identityCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            setupLabel("私钥") {
                Text(model.configIdentity.isEmpty ? "由该 Host 别名决定" : model.configIdentity)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var identityCaption: String {
        if model.identityFile.isEmpty {
            if model.keys.isEmpty {
                return "没有在 ~/.ssh 里找到私钥。留空时 ssh 会使用 ssh-agent，或它自己的默认密钥。"
            }
            return "不指定私钥时，ssh 使用 ssh-agent 或它自己的默认密钥。"
        }
        return model.identityFile
    }

    private var testRow: some View {
        HStack(spacing: 10) {
            Button("测试连接") {
                Task { await model.testConnection() }
            }
            .disabled(model.isTesting)
            .keyboardShortcut(.defaultAction)

            if model.isTesting {
                ProgressView()
                    .controlSize(.small)
                Text(model.testStatus)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }

    private var resultPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let error = model.testError {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .padding(.top, 1)
                    Text(error)
                        .font(.callout)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if let check = model.cliCheck {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(connectedLine)
                        .font(.callout.weight(.medium))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                cliReport(check)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(SetupSurface())
    }

    private func cliReport(_ check: FirstRunCLICheck) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let failure = check.failure {
                Text("已连上，但没能确认 claude、grok、codex 是否安装。")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Text(failure)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(AgentKind.allCases) { kind in
                    cliRow(kind, found: check.found.contains(kind))
                }
                if check.found.isEmpty {
                    Text("这台机器上没有找到这三个命令。项目仍然可以创建，装好其中一个之后才能开始对话。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func cliRow(_ kind: AgentKind, found: Bool) -> some View {
        HStack(spacing: 8) {
            AgentKindIcon(kind: kind, size: 16)
            Text(kind.displayName)
            Spacer(minLength: 8)
            Text(found ? "已找到" : "未找到")
                .foregroundStyle(found ? Color.primary : Color.secondary)
        }
    }

    private var connectedLine: String {
        guard let profile = model.verifiedProfile else { return "已连通" }
        var line = "已连通 \(profile.displayTarget)"
        if let os = profile.remoteOS {
            line += " · \(Self.osTitle(os))"
        }
        if let alias = profile.sshConfigAlias, !alias.isEmpty {
            line += "（\(alias)）"
        }
        return line
    }

    private static func osTitle(_ os: RemoteOSKind) -> String {
        switch os {
        case .macOS: return "macOS"
        case .linux: return "Linux"
        case .windows: return "Windows"
        }
    }
}

// MARK: - Project

/// Directory list plus a path field. A failed listing does not block creation:
/// the typed path is what gets stored.
private struct FirstRunProjectStep: View {
    let profile: HostProfile
    @ObservedObject var store: HostStore
    let onBack: () -> Void

    @StateObject private var browser: ProjectBrowserModel
    @State private var name = ""
    @State private var path: String
    @State private var listingGeneration = 0
    @State private var didCommit = false

    init(profile: HostProfile, store: HostStore, onBack: @escaping () -> Void) {
        self.profile = profile
        self.store = store
        self.onBack = onBack
        _browser = StateObject(wrappedValue: ProjectBrowserModel(host: profile, initialPath: "~"))
        _path = State(initialValue: "~")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("第 2 步，共 2 步")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("创建第一个项目")
                    .font(.title2.weight(.semibold))
                Text("\(profile.name) · \(profile.displayTarget)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("选一个远端目录作为工作区，也可以直接填写路径。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            setupLabel("项目名称") {
                TextField("项目名称", text: $name, prompt: Text(fallbackName(for: path)))
                    .textFieldStyle(.roundedBorder)
            }

            setupLabel("远端路径") {
                HStack(spacing: 8) {
                    Button {
                        goUp()
                    } label: {
                        Image(systemName: "arrow.up")
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!canGoUp)
                    .help("上级目录")

                    TextField("路径", text: $path, prompt: Text("~"))
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .onSubmit { openDirectory(path) }

                    if browser.isLoading {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }

            listing

            HStack {
                Button("上一步", action: onBack)
                Spacer()
                Button("创建项目") { commit() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canCommit || didCommit)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .task {
            await browser.start()
            guard browser.error == nil else { return }
            let current = path.trimmingCharacters(in: .whitespacesAndNewlines)
            if current.isEmpty || current == "~" || current == "~/" {
                path = browser.path
            }
        }
    }

    private var listing: some View {
        Group {
            if let error = browser.error {
                VStack(spacing: 6) {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                    Text("目录暂时列不出来，仍可以使用上面的路径创建项目。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if browser.isLoading && browser.directories.isEmpty {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if browser.directories.isEmpty {
                Text("没有子文件夹")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(browser.directories) { entry in
                            Button {
                                openDirectory(entry.path)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "folder")
                                        .foregroundStyle(.secondary)
                                    Text(entry.name)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 12)
                                .frame(height: 36)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .modifier(SetupHover())
                        }
                    }
                }
            }
        }
        .frame(height: 220)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .modifier(SetupSurface())
    }

    private var canGoUp: Bool {
        browser.parentPath != nil && normalized(path) == normalized(browser.path)
    }

    private var canCommit: Bool {
        !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func goUp() {
        guard canGoUp, let parent = browser.parentPath else { return }
        openDirectory(parent)
    }

    private func openDirectory(_ newPath: String) {
        listingGeneration += 1
        let generation = listingGeneration
        Task {
            await browser.load(newPath)
            guard generation == listingGeneration, browser.error == nil else { return }
            path = browser.path
        }
    }

    private func commit() {
        let trimmedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !didCommit, !trimmedPath.isEmpty else { return }
        didCommit = true
        var host = profile
        host.remotePath = trimmedPath
        let typedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        store.upsert(host)
        store.upsertProject(
            ProjectItem(
                hostID: host.id,
                name: typedName.isEmpty ? fallbackName(for: trimmedPath) : typedName,
                remotePath: trimmedPath
            )
        )
        // upsert 只是防抖排队。向导这一步是用户刚配好的唯一主机，马上写完。
        store.flushPendingSave()
    }

    private func fallbackName(for path: String) -> String {
        var trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.count > 1, let last = trimmed.last, last == "/" || last == "\\" {
            trimmed.removeLast()
        }
        if trimmed.isEmpty || trimmed == "~" || trimmed == "/" { return "主目录" }
        guard let index = trimmed.lastIndex(where: { $0 == "/" || $0 == "\\" }) else { return trimmed }
        let leaf = String(trimmed[trimmed.index(after: index)...])
        if leaf.isEmpty || leaf == "~" { return "主目录" }
        return leaf
    }

    private func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Model

struct FirstRunCLICheck {
    var found: Set<AgentKind>
    var failure: String?
}

@MainActor
final class FirstRunModel: ObservableObject {
    enum Step {
        case connect
        case project
    }

    @Published var step: Step = .connect
    @Published var name = ""
    @Published var host = ""
    @Published var user = NSUserName()
    @Published var port = 22
    @Published var identityFile = ""
    /// Empty means the form is filled in by hand. Otherwise a `~/.ssh/config` alias.
    @Published var aliasChoice = ""
    @Published var configIdentity = ""
    @Published private(set) var optionsReady = false
    @Published var configHosts: [SSHConfigHost] = []
    @Published var keys: [SSHPrivateKey] = []

    @Published var isTesting = false
    @Published var testStatus = ""
    @Published var testError: String?
    @Published var verifiedProfile: HostProfile?
    @Published var cliCheck: FirstRunCLICheck?

    /// Stable for the lifetime of the wizard so the probe and the project
    /// browser keep using one host id.
    private let draftHostID = UUID()
    private var testGeneration = 0

    var selectedAlias: String? {
        aliasChoice.isEmpty ? nil : aliasChoice
    }

    var canContinue: Bool { verifiedProfile != nil && !isTesting }

    /// Connection inputs only. The display name is not part of the SSH check,
    /// so editing it must not throw away a successful test.
    var draftToken: String {
        let identity = selectedAlias == nil ? identityFile : configIdentity
        return "\(selectedAlias ?? "")|\(host)|\(user)|\(port)|\(identity)"
    }

    func loadLocalOptionsIfNeeded() {
        guard !optionsReady else { return }
        readLocalFiles()
        if selectedAlias == nil && identityFile.isEmpty {
            identityFile = keys.first?.path ?? ""
        }
        // No local key, but ssh config names real hosts: start there instead of a blank address.
        if keys.isEmpty, aliasChoice.isEmpty, let first = configHosts.first {
            aliasChoice = first.alias
            applyAliasFields(previous: "", choice: first.alias)
        }
        optionsReady = true
    }

    func reloadLocalOptions() {
        readLocalFiles()
        guard let alias = selectedAlias else { return }
        guard let entry = configHosts.first(where: { $0.alias == alias }) else {
            aliasChoice = ""
            configIdentity = ""
            return
        }
        host = entry.hostName
        user = entry.user
        port = entry.port
        configIdentity = entry.identityFile
    }

    /// Fills host, user, port and the config identity from the alias the picker just chose.
    /// `aliasChoice` itself is already updated by the picker.
    func applyAliasFields(previous: String, choice: String) {
        if choice.isEmpty {
            configIdentity = ""
            return
        }
        guard let entry = configHosts.first(where: { $0.alias == choice }) else {
            aliasChoice = ""
            configIdentity = ""
            return
        }
        host = entry.hostName
        user = entry.user
        port = entry.port
        configIdentity = entry.identityFile
        if name.isEmpty || name == previous {
            name = choice
        }
    }

    func invalidateVerification() {
        guard verifiedProfile != nil || cliCheck != nil || testError != nil || isTesting else { return }
        testGeneration += 1
        verifiedProfile = nil
        cliCheck = nil
        testError = nil
        isTesting = false
        testStatus = ""
    }

    func beginProjectStep() {
        guard var profile = verifiedProfile else { return }
        profile.name = resolvedName()
        verifiedProfile = profile
        step = .project
    }

    func testConnection() async {
        testGeneration += 1
        let generation = testGeneration
        testError = nil
        verifiedProfile = nil
        cliCheck = nil
        guard let profile = makeProfile() else {
            isTesting = false
            testStatus = ""
            return
        }

        isTesting = true
        testStatus = "正在连接…"
        let client = SSHClient(profile: profile, controlPathSuffix: "setup-\(generation)")
        do {
            try await client.connect()
            guard generation == testGeneration else {
                await release(client)
                return
            }
            testStatus = "正在检查 claude、grok、codex…"
            let os = await client.osKind
            let check = await probeAgents(on: client)
            await release(client)
            guard generation == testGeneration else { return }
            var saved = profile
            saved.remoteOS = os
            saved.name = resolvedName()
            verifiedProfile = saved
            cliCheck = check
            isTesting = false
            testStatus = ""
        } catch {
            await release(client)
            guard generation == testGeneration else { return }
            testError = failureMessage(for: error)
            isTesting = false
            testStatus = ""
        }
    }

    private func readLocalFiles() {
        configHosts = SSHConfigReader.loadEntries()
        keys = SSHPrivateKeyListing.load()
    }

    private func resolvedName() -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let selectedAlias, !selectedAlias.isEmpty { return selectedAlias }
        let trimmedUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedUser.isEmpty { return trimmedHost.isEmpty ? "主机" : trimmedHost }
        return "\(trimmedUser)@\(trimmedHost)"
    }

    private func makeProfile() -> HostProfile? {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedHost.isEmpty {
            testError = "请填写主机地址。"
            return nil
        }
        if trimmedHost.contains(where: \.isWhitespace) {
            testError = "主机地址不能包含空格。"
            return nil
        }
        if trimmedHost.contains("@") {
            testError = "用户名请写在「用户」一栏，主机只填写地址或 IP。"
            return nil
        }
        if trimmedUser.isEmpty {
            testError = "请填写用户名。"
            return nil
        }
        if !(1...65535).contains(port) {
            testError = "端口需要在 1 到 65535 之间。"
            return nil
        }

        let identity = selectedAlias == nil
            ? identityFile.trimmingCharacters(in: .whitespacesAndNewlines)
            : configIdentity
        if selectedAlias == nil, !identity.isEmpty, !Self.fileExists(identity) {
            testError = "找不到私钥 \(identity)。可以改选另一把，或改成「不指定，使用 ssh-agent」。"
            return nil
        }

        return HostProfile(
            id: draftHostID,
            name: resolvedName(),
            host: trimmedHost,
            user: trimmedUser,
            port: port,
            identityFile: identity,
            remotePath: "~",
            notes: "",
            sshConfigAlias: selectedAlias
        )
    }

    private func failureMessage(for error: Error) -> String {
        var message = SSHConnectFeedback.explain(error)
        if selectedAlias != nil, !configIdentity.isEmpty, !Self.fileExists(configIdentity) {
            message = "配置里的私钥不存在：\(configIdentity)\n" + message
        }
        return message
    }

    /// Same login PATH the app uses to launch an agent, so "已找到" means a later
    /// session can start that binary.
    private func probeAgents(on client: SSHClient) async -> FirstRunCLICheck {
        do {
            let shell = await client.shellKind
            let output = try await client.run(Self.agentProbeScript(for: shell))
            return FirstRunCLICheck(found: Self.parseAgents(output), failure: nil)
        } catch {
            let raw = (error as? SSHError)?.errorDescription ?? error.localizedDescription
            return FirstRunCLICheck(found: [], failure: SSHConnectFeedback.oneLine(raw))
        }
    }

    private static func agentProbeScript(for shell: RemoteShellKind) -> String {
        switch shell {
        case .unix:
            return """
            for name in claude grok codex; do
              if command -v "$name" >/dev/null 2>&1; then
                printf "%s\\n" "$name"
              fi
            done
            """
        case .powershell:
            return """
            foreach ($name in @('claude','grok','codex')) {
              if (Get-Command $name -ErrorAction SilentlyContinue) { Write-Output $name }
            }
            """
        }
    }

    private static func parseAgents(_ output: String) -> Set<AgentKind> {
        var found = Set<AgentKind>()
        for line in output.split(whereSeparator: \.isNewline) {
            let name = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let kind = AgentKind.allCases.first(where: { $0.remoteBinary == name }) {
                found.insert(kind)
            }
        }
        return found
    }

    private static func fileExists(_ path: String) -> Bool {
        let expanded = NSString(string: path).expandingTildeInPath
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory)
            && !isDirectory.boolValue
    }

    private func release(_ client: SSHClient) async {
        guard await client.isConnected else { return }
        await client.disconnect()
    }
}

// MARK: - SSH errors

enum SSHConnectFeedback {
    static func explain(_ error: Error) -> String {
        let raw: String
        switch error {
        case let ssh as SSHError:
            raw = ssh.errorDescription ?? "SSH 连接失败"
        default:
            raw = error.localizedDescription
        }
        let summary = summary(for: raw)
        let detail = oneLine(raw)
        if detail.isEmpty || detail == summary { return summary }
        return summary + "\n" + detail
    }

    static func oneLine(_ text: String) -> String {
        let collapsed = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if collapsed.count <= 400 { return collapsed }
        return String(collapsed.prefix(400)) + "…"
    }

    private static func summary(for raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("passphrase") {
            return "这把私钥带有口令。测试连接不会弹出询问。请先用 ssh-add 把它加进 ssh-agent，再把私钥改成「不指定」，或换一把没有口令的密钥。"
        }
        if lower.contains("unprotected private key") || lower.contains("bad permissions") || lower.contains("not accessible") {
            return "私钥无法读取。请确认文件存在，并且只有本人可读（chmod 600）。"
        }
        if lower.contains("permission denied") && lower.contains("publickey") {
            return "密钥认证失败。这台机器拒绝了当前私钥。请换一把 ~/.ssh 里的密钥，或改用 ~/.ssh/config 里的 Host 别名。"
        }
        if lower.contains("permission denied") {
            return "认证失败。请检查用户名和密钥是否匹配。"
        }
        if lower.contains("connection refused") {
            return "连接被拒绝。请确认地址和端口，以及远端的 ssh 服务是否在运行。"
        }
        if lower.contains("timed out") || lower.contains("超时") {
            return "连接超时。请确认这台电脑能访问该主机，端口是否正确，防火墙是否放行。"
        }
        if lower.contains("could not resolve")
            || lower.contains("nodename nor servname")
            || lower.contains("name or service not known")
            || lower.contains("temporary failure in name resolution") {
            return "无法解析主机名。请检查地址是否写对。"
        }
        if lower.contains("no route to host") {
            return "无法路由到该主机。请确认它在线，并且和这台电脑网络相通。"
        }
        if lower.contains("network is unreachable") {
            return "网络不可达。请检查这台电脑的网络。"
        }
        if lower.contains("host key verification failed") {
            return "主机密钥校验失败。~/.ssh/known_hosts 里的记录和这台机器对不上。"
        }
        if lower.contains("kex_exchange_identification") || lower.contains("connection reset") {
            return "远端在完成 SSH 握手前断开了。请确认这个端口上跑的是 ssh，而不是别的服务。"
        }
        if lower.contains("connection closed") {
            return "远端关掉了连接。常见原因是认证失败，或这个端口不是 ssh。"
        }
        if lower.contains("无法启动 ssh") {
            return "这台电脑无法启动 ssh。"
        }
        if lower.contains("controlmaster") {
            return "没有建立 SSH 连接。"
        }
        return "连接失败。"
    }
}

// MARK: - Chrome

@ViewBuilder
private func setupLabel<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 4) {
        Text(title)
            .font(.caption)
            .foregroundStyle(.secondary)
        content()
    }
}

private struct SetupSurface: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
            )
    }
}

private struct SetupHover: ViewModifier {
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .background(Color.primary.opacity(isHovered ? 0.08 : 0))
            .onHover { isHovered = $0 }
    }
}
