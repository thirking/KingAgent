import SwiftUI

/// 「检查更新…」的结果。只展示版本、发布说明和下载链接，不在应用内替换安装包。
struct UpdateSheet: View {
    @ObservedObject var checker: UpdateChecker

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(.title2.weight(.semibold))
            content
            buttons
        }
        .padding(24)
        .frame(width: 460)
    }

    private var title: String {
        switch checker.phase {
        case .idle, .checking:
            return "正在检查更新"
        case .upToDate:
            return "已是最新版本"
        case .available:
            return "发现新版本"
        case .notConfigured:
            return "尚未配置更新源"
        case .failed:
            return "检查更新失败"
        }
    }

    @ViewBuilder
    private var content: some View {
        switch checker.phase {
        case .idle, .checking:
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text("正在向更新源查询新版本…")
                    .foregroundStyle(.secondary)
            }
        case .upToDate:
            Text("当前版本 \(currentVersionLabel)")
                .textSelection(.enabled)
            Text("没有比这更新的发布。")
                .foregroundStyle(.secondary)
        case .available(let release):
            availableContent(release)
        case .notConfigured:
            notConfiguredContent
        case .failed(let message):
            Text("当前版本 \(currentVersionLabel)")
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Text(message)
                .textSelection(.enabled)
        }
    }

    private var currentVersionLabel: String {
        "\(AppInfo.version)（\(AppInfo.build)）"
    }

    private func availableContent(_ release: UpdateRelease) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("当前版本 \(currentVersionLabel)")
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Text("新版本 \(release.versionLabel)")
                    .font(.headline)
                    .textSelection(.enabled)
                if let published = displayDate(release.pubDate) {
                    Text("发布于 \(published)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            if release.notes.isEmpty {
                Text("这次发布没有附带说明。")
                    .foregroundStyle(.secondary)
            } else {
                Text("发布说明")
                    .font(.subheadline.weight(.semibold))
                ScrollView {
                    Text(release.notes)
                        .font(.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 220)
            }
            if !release.sha256.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("SHA-256")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(release.sha256)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
            if let url = release.downloadURL {
                Link(url.absoluteString, destination: url)
                    .font(.caption)
                    .lineLimit(3)
                Text("下载完成后打开磁盘映像，把 KingAgent 拖到「应用程序」并替换原来的应用。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("这份更新没有公开的下载地址。请维护者配置 UPDATE_DOWNLOAD_BASE_URL、UPDATE_DMG_URL 或 PUBLIC_RELEASE_REPO 后重新发布。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    private var notConfiguredContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("当前版本 \(currentVersionLabel)")
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Text("KingAgent 不会直接查询 GitHub Releases。仓库是私有的，未登录的请求会得到 404。")
            Text("请维护者把公开的 appcast.json 地址写进应用：打包时设置 UPDATE_FEED_URL，或在本机终端执行：")
            Text("defaults write com.thirking.KingAgent KAUpdateFeedURL -string \"https://example.com/appcast.json\"")
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
            Text("写好后重新打开「检查更新…」。")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var buttons: some View {
        HStack {
            Spacer()
            switch checker.phase {
            case .idle, .checking:
                Button("取消") { checker.cancelCheck() }
            case .available(let release):
                Button("稍后") { checker.skipCurrentRelease() }
                if release.downloadURL != nil {
                    Button("下载") { checker.openDownload() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            case .failed:
                Button("好") { checker.presentSheet = false }
                Button("重试") { checker.checkNow() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            case .upToDate, .notConfigured:
                Button("好") { checker.presentSheet = false }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func displayDate(_ raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime]
        guard let date = parser.date(from: raw) else { return nil }
        let display = DateFormatter()
        display.locale = Locale(identifier: "zh_CN")
        display.dateStyle = .long
        display.timeStyle = .short
        return display.string(from: date)
    }
}
