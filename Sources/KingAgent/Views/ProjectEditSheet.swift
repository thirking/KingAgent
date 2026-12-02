import SwiftUI

/// Browses one host's remote directories for `ProjectEditSheet`.
/// Remote paths are the only kind this app knows about, so the listing runs over SSH.
@MainActor
final class ProjectBrowserModel: ObservableObject {
    @Published var path: String
    @Published var directories: [RemoteFileEntry] = []
    @Published var isLoading = false
    @Published var error: String?

    private let host: HostProfile
    private var fs: RemoteFS?
    private var started = false

    init(host: HostProfile, initialPath: String) {
        // The SSH client is created on first use, not here. SwiftUI evaluates this
        // initializer again on every parent refresh and throws the extra object away;
        // a client born in `init` would `deinit` and unlink the live ControlMaster socket.
        self.host = host
        self.path = initialPath.isEmpty ? host.remotePath : initialPath
    }

    func start() async {
        guard !started else { return }
        started = true
        await load(path)
    }

    /// A private socket: this client dies with the model, and `SSHClient.deinit` unlinks
    /// its ControlMaster socket — sharing it would tear down the host's live connection.
    private func client() -> RemoteFS {
        if let fs { return fs }
        let ssh = SSHClient(profile: host, controlPathSuffix: "project")
        let created = RemoteFS(ssh: ssh, profile: host)
        fs = created
        return created
    }

    func load(_ newPath: String) async {
        let fs = client()
        let target = (try? await fs.expandPath(newPath)) ?? newPath
        isLoading = true
        error = nil
        defer { isLoading = false }
        do {
            // Only folders: a project root is a directory, and files would just be noise.
            directories = try await fs.listDirectory(target).filter(\.isDirectory)
            path = target
        } catch {
            self.error = error.localizedDescription
            directories = []
        }
    }

    /// One level up, or nil at a root so the button can disable itself.
    var parentPath: String? {
        let trimmed = Self.strippingTrailingSeparators(path)
        guard let idx = trimmed.lastIndex(where: Self.isSeparator) else { return nil }
        let parent = String(trimmed[..<idx])
        // At a filesystem root there is nowhere left to go.
        if parent.isEmpty { return trimmed.count == 1 ? nil : "/" }
        // A bare drive letter is not a directory; "C:" has to keep its separator.
        if parent.count == 2, parent.hasSuffix(":") { return parent + "\\" }
        return parent
    }

    /// Last path component — the project name to fall back on when the field is left empty.
    var folderName: String {
        let trimmed = Self.strippingTrailingSeparators(path)
        guard let idx = trimmed.lastIndex(where: Self.isSeparator) else { return trimmed }
        let name = String(trimmed[trimmed.index(after: idx)...])
        return name.isEmpty ? trimmed : name
    }

    private static func isSeparator(_ c: Character) -> Bool { c == "/" || c == "\\" }

    private static func strippingTrailingSeparators(_ path: String) -> String {
        var trimmed = path
        while trimmed.count > 1, let last = trimmed.last, isSeparator(last) {
            trimmed.removeLast()
        }
        return trimmed
    }
}

/// 「添加项目」creates a project by browsing a host's directories;「编辑项目」only renames
/// one, so the path is shown as plain text and never written back.
struct ProjectEditSheet: View {
    let host: HostProfile
    @ObservedObject var store: HostStore
    let project: ProjectItem
    let isAdding: Bool
    @Environment(\.dismiss) private var dismiss
    @StateObject private var browser: ProjectBrowserModel
    @State private var name: String
    @FocusState private var nameFocused: Bool

    init(host: HostProfile, store: HostStore, project: ProjectItem, isAdding: Bool) {
        self.host = host
        self.store = store
        self.project = project
        self.isAdding = isAdding
        _browser = StateObject(
            wrappedValue: ProjectBrowserModel(host: host, initialPath: project.remotePath)
        )
        _name = State(initialValue: project.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            nameField
            if isAdding {
                pathRow
                listing
            } else {
                readOnlyPath
            }
            footer
        }
        .padding(20)
        .frame(width: 460)
        .onAppear { nameFocused = true }
        .task {
            guard isAdding else { return }
            await browser.start()
        }
    }

    private var title: String { isAdding ? "创建项目" : "编辑项目" }

    private var header: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.title2.weight(.semibold))
            Spacer(minLength: 0)
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .medium))
                    // AppKit adaptive color — borderless buttons ignore SwiftUI secondary.
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("关闭")
        }
    }

    private var nameField: some View {
        HStack(spacing: 0) {
            Image(systemName: "folder")
                .font(.system(size: 14))
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                .frame(width: 44)
            Divider()
            TextField("项目名称", text: $name)
                .textFieldStyle(.plain)
                .focused($nameFocused)
                .padding(.horizontal, 12)
        }
        .frame(height: 44)
        .modifier(FieldSurface())
    }

    private var pathRow: some View {
        HStack(spacing: 10) {
            Button {
                guard let parent = browser.parentPath else { return }
                Task { await browser.load(parent) }
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 15))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(browser.parentPath == nil)
            .help("上级目录")

            TextField("路径", text: $browser.path)
                .textFieldStyle(.plain)
                .padding(.horizontal, 14)
                .frame(height: 40)
                .modifier(FieldSurface())
                .onSubmit { Task { await browser.load(browser.path) } }
        }
    }

    /// Editing never moves a project, so its path is display-only.
    private var readOnlyPath: some View {
        Text(project.remotePath)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 40)
            .modifier(FieldSurface())
    }

    private var listing: some View {
        Group {
            if let error = browser.error {
                message(error, isError: true)
            } else if browser.isLoading && browser.directories.isEmpty {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if browser.directories.isEmpty {
                message("没有子文件夹", isError: false)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(browser.directories) { entry in
                            directoryRow(entry)
                        }
                    }
                }
            }
        }
        .frame(height: 220)
        // Row hover fills are square; without this they poke through the rounded border.
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .modifier(FieldSurface())
    }

    private func message(_ text: String, isError: Bool) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(isError ? Color.red : Color(nsColor: .secondaryLabelColor))
            .multilineTextAlignment(.center)
            .lineLimit(4)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func directoryRow(_ entry: RemoteFileEntry) -> some View {
        Button {
            Task { await browser.load(entry.path) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "folder")
                    .font(.system(size: 14))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                Text(entry.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .frame(height: 40)
            .contentShape(Rectangle())
            .rowHoverHighlight()
        }
        .buttonStyle(.plain)
    }

    private var footer: some View {
        HStack(spacing: 14) {
            Spacer(minLength: 0)
            Button("取消") { dismiss() }
                .buttonStyle(.plain)
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                .keyboardShortcut(.cancelAction)
            Button {
                commit()
            } label: {
                Text(isAdding ? "创建项目" : "保存")
                    .font(.body.weight(.medium))
                    .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                    .padding(.horizontal, 20)
                    .frame(height: 38)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.primary)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canCommit)
            .opacity(canCommit ? 1 : 0.35)
            .keyboardShortcut(.defaultAction)
        }
    }

    /// Creating needs a folder this host actually served, otherwise a typo in the path
    /// field would silently create a project pointing nowhere. Renaming only needs a name.
    private var canCommit: Bool {
        if isAdding {
            return browser.error == nil
                && !browser.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return !trimmedName.isEmpty
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func commit() {
        if isAdding {
            let path = browser.path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { return }
            store.upsertProject(
                ProjectItem(
                    hostID: host.id,
                    // A blank name falls back to the folder, same as the new-conversation form.
                    name: trimmedName.isEmpty ? browser.folderName : trimmedName,
                    remotePath: path
                )
            )
        } else {
            guard !trimmedName.isEmpty else { return }
            store.renameProject(id: project.id, name: trimmedName)
        }
        dismiss()
    }
}

/// Bordered surface shared by the name field, the path field and the listing.
private struct FieldSurface: ViewModifier {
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

/// Same tint as the sidebar's hover highlight — `.plain` buttons never report hover.
private struct RowHoverHighlight: ViewModifier {
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .background(Color.primary.opacity(isHovered ? 0.10 : 0))
            .onHover { isHovered = $0 }
    }
}

private extension View {
    func rowHoverHighlight() -> some View {
        modifier(RowHoverHighlight())
    }
}
