import AppKit
import Combine
import Foundation

/// 应用内更新读一份公开的 `appcast.json`，不调用 GitHub API。
///
/// 仓库是私有的，未登录的 `api.github.com` / Release 资源会返回 404。
/// 地址按这个顺序取：环境变量 `KA_UPDATE_FEED_URL`、UserDefaults `KAUpdateFeedURL`、
/// 安装包 Info.plist 里的 `KAUpdateFeedURL`（`scripts/package_app.sh` 从 `UPDATE_FEED_URL`
/// 或 `PUBLIC_RELEASE_REPO` 写进去）。都没有时菜单仍可点开，后台不发起任何请求。
enum UpdateFeedConfiguration {
    static let defaultsKey = "KAUpdateFeedURL"
    static let plistKey = "KAUpdateFeedURL"
    static let environmentKey = "KA_UPDATE_FEED_URL"

    static func resolvedURL() -> URL? {
        let stored = UserDefaults.standard.string(forKey: defaultsKey)
        let bundled = Bundle.main.object(forInfoDictionaryKey: plistKey) as? String
        let candidates = [
            ProcessInfo.processInfo.environment[environmentKey],
            stored,
            bundled,
        ]
        for candidate in candidates {
            guard let candidate, let url = allowedWebURL(candidate) else { continue }
            return url
        }
        return nil
    }

    /// https，或本机 http。拒绝带用户名密码的地址，避免把凭据带进请求。
    static func allowedWebURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty,
              url.user == nil,
              url.password == nil
        else { return nil }
        if scheme == "https" { return url }
        if scheme == "http", host == "localhost" || host == "127.0.0.1" || host == "::1" {
            return url
        }
        return nil
    }
}

struct AppVersion: Comparable, Equatable, Sendable {
    var major: Int
    var minor: Int
    var patch: Int
    var build: Int

    static var current: AppVersion {
        parse(version: AppInfo.version, build: AppInfo.build)
            ?? AppVersion(major: 0, minor: 0, patch: 0, build: 0)
    }

    static func parse(version: String, build: String) -> AppVersion? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let major = component(parts[0]),
              let minor = component(parts[1]),
              let patch = component(parts[2]),
              let buildNumber = component(Substring(build))
        else { return nil }
        return AppVersion(major: major, minor: minor, patch: patch, build: buildNumber)
    }

    private static func component(_ raw: Substring) -> Int? {
        guard !raw.isEmpty, raw.allSatisfy(\.isNumber), let value = Int(raw), value >= 0 else {
            return nil
        }
        return value
    }

    static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        return lhs.build < rhs.build
    }
}

struct UpdateRelease: Equatable, Sendable {
    var version: String
    var build: String
    var title: String
    var notes: String
    var downloadURL: URL?
    var sha256: String
    var pubDate: String

    var identity: String { "\(version)+\(build)" }
    var versionLabel: String { "\(version)（\(build)）" }

    init(item: UpdateFeedItem) {
        version = item.version
        build = item.build
        let trimmedTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        title = trimmedTitle.isEmpty ? "KingAgent \(item.version)" : trimmedTitle
        notes = item.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        downloadURL = UpdateFeedConfiguration.allowedWebURL(item.downloadURL)
        sha256 = item.sha256.trimmingCharacters(in: .whitespacesAndNewlines)
        pubDate = item.pubDate.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct UpdateFeed: Decodable, Sendable {
    var version: Int?
    var items: [UpdateFeedItem]
}

struct UpdateFeedItem: Decodable, Sendable, Equatable {
    var version: String
    var build: String
    var title: String
    var notes: String
    var downloadURL: String
    var sha256: String
    var pubDate: String

    enum CodingKeys: String, CodingKey {
        case version, build, title, notes, downloadURL, sha256, pubDate
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let version = Self.flexibleString(container, .version),
              let build = Self.flexibleString(container, .build)
        else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "version and build are required"
            ))
        }
        self.version = version
        self.build = build
        title = Self.flexibleString(container, .title) ?? ""
        notes = Self.flexibleString(container, .notes) ?? ""
        downloadURL = Self.flexibleString(container, .downloadURL) ?? ""
        sha256 = Self.flexibleString(container, .sha256) ?? ""
        pubDate = Self.flexibleString(container, .pubDate) ?? ""
    }

    /// 手写的 appcast 里 build 有时是数字。两种都认。
    private static func flexibleString(
        _ container: KeyedDecodingContainer<CodingKeys>,
        _ key: CodingKeys
    ) -> String? {
        if let string = try? container.decode(String.self, forKey: key) {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = try? container.decode(Int.self, forKey: key) {
            return String(number)
        }
        return nil
    }
}

/// 更新源正文的上限。放在类外面，后台请求不在主线程上读它。
private enum UpdateFeedLimits {
    static let maxBytes = 512 * 1024
}

/// 后台请求的结果。不放进主线程类里，避免被标成 MainActor 之后无法从请求函数返回。
private enum UpdateLoadOutcome: Sendable {
    case upToDate
    case available(UpdateRelease)
    case failed(String)
}

/// 菜单里的「检查更新…」和一天一次的后台检查。
///
/// 不下载、不替换应用。Sparkle 的应用内安装需要 Developer ID 和 EdDSA 签名，
/// 而这条发布流水线在没有 Apple 证书时只做 ad-hoc 签名。这里只打开 appcast 里的下载链接。
@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        case available(UpdateRelease)
        case notConfigured
        case failed(String)
    }

    @Published var phase: Phase = .idle
    @Published var presentSheet = false

    private static let lastCheckKey = "KAUpdateLastCheckAt"
    private static let skippedKey = "KAUpdateSkippedVersion"
    /// 一天一次。菜单里的手动检查不受这个间隔限制。
    private static let checkInterval: TimeInterval = 24 * 60 * 60

    private var startupGraceElapsed = false
    private var inFlight = false
    private var requestID = 0
    private var activationObserver: NSObjectProtocol?
    /// 后台查出新版本时如果应用不在前台，先记下，等用户回来再打开，避免把窗口抢到前面。
    private var pendingAutomaticRelease: UpdateRelease?

    var offeredRelease: UpdateRelease? {
        if case .available(let release) = phase { return release }
        return nil
    }

    func startBackgroundChecks() {
        guard activationObserver == nil else { return }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleActivation()
            }
        }
        Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                return
            }
            self.startupGraceElapsed = true
            while !Task.isCancelled {
                self.backgroundCheckIfDue()
                do {
                    try await Task.sleep(for: .seconds(Self.checkInterval))
                } catch {
                    return
                }
            }
        }
    }

    func checkNow() {
        begin(automatic: false)
    }

    func cancelCheck() {
        requestID += 1
        inFlight = false
        phase = .idle
        presentSheet = false
    }

    func skipCurrentRelease() {
        if let release = offeredRelease {
            UserDefaults.standard.set(release.identity, forKey: Self.skippedKey)
        }
        presentSheet = false
    }

    func openDownload() {
        guard let url = offeredRelease?.downloadURL else { return }
        NSWorkspace.shared.open(url)
        presentSheet = false
    }

    private func handleActivation() {
        if let release = pendingAutomaticRelease {
            pendingAutomaticRelease = nil
            phase = .available(release)
            let skipped = UserDefaults.standard.string(forKey: Self.skippedKey)
            if skipped != release.identity {
                presentSheet = true
            }
        }
        backgroundCheckIfDue()
    }

    private func backgroundCheckIfDue() {
        guard startupGraceElapsed else { return }
        guard !presentSheet else { return }
        guard !inFlight else { return }
        guard UpdateFeedConfiguration.resolvedURL() != nil else { return }
        let last = UserDefaults.standard.double(forKey: Self.lastCheckKey)
        if last > 0, Date().timeIntervalSince1970 - last < Self.checkInterval {
            return
        }
        begin(automatic: true)
    }

    private func begin(automatic: Bool) {
        guard let url = UpdateFeedConfiguration.resolvedURL() else {
            if !automatic {
                phase = .notConfigured
                presentSheet = true
            }
            return
        }
        if inFlight {
            if !automatic {
                phase = .checking
                presentSheet = true
            }
            return
        }
        pendingAutomaticRelease = nil
        requestID += 1
        let id = requestID
        inFlight = true
        // 请求一发出就记时间。失败、取消或离线都不再在同一天里反复打这台服务器；
        // 菜单上的「检查更新…」不看这个时间。
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastCheckKey)
        if !automatic {
            phase = .checking
            presentSheet = true
        }
        let priority: TaskPriority = automatic ? .utility : .userInitiated
        Task(priority: priority) { @MainActor in
            let outcome = await Self.loadFeed(from: url)
            guard id == self.requestID else { return }
            self.inFlight = false
            self.finish(outcome, automatic: automatic)
        }
    }

    private func finish(_ outcome: UpdateLoadOutcome, automatic: Bool) {
        switch outcome {
        case .upToDate:
            phase = .upToDate
            if !automatic {
                presentSheet = true
            }
        case .available(let release):
            phase = .available(release)
            let skipped = UserDefaults.standard.string(forKey: Self.skippedKey) == release.identity
            if !automatic || presentSheet {
                // 手动检查，或后台检查进行中用户已经打开了这张面板：直接显示结果。
                // 「稍后」只压住还没打开的自动弹窗。
                presentSheet = true
            } else if !skipped {
                if NSApp.isActive {
                    presentSheet = true
                } else {
                    pendingAutomaticRelease = release
                }
            }
        case .failed(let message):
            phase = .failed(message)
            if !automatic {
                presentSheet = true
            }
        }
    }

    private nonisolated static func loadFeed(from url: URL) async -> UpdateLoadOutcome {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(
            "KingAgent/\(AppInfo.version) (Macintosh; update-check)",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        let host = url.host ?? url.absoluteString
        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failed("更新源没有返回有效的响应。")
            }
            if let final = http.url, UpdateFeedConfiguration.allowedWebURL(final.absoluteString) == nil {
                return .failed("更新源跳转到了不允许的地址。")
            }
            switch http.statusCode {
            case 200:
                break
            case 404:
                return .failed(notFoundMessage(host: host))
            case 401, 403:
                return .failed("更新源拒绝访问（HTTP \(http.statusCode)）。请使用不需要登录的公开地址。")
            default:
                return .failed("更新源返回 HTTP \(http.statusCode)。")
            }
            if let length = http.value(forHTTPHeaderField: "Content-Length"),
               let declared = Int(length), declared > UpdateFeedLimits.maxBytes {
                return .failed("更新源太大（\(host)）。")
            }
            var data = Data()
            data.reserveCapacity(64 * 1024)
            for try await byte in bytes {
                if data.count >= UpdateFeedLimits.maxBytes {
                    return .failed("更新源超过了 \(UpdateFeedLimits.maxBytes / 1024) KB，已停止读取。")
                }
                data.append(byte)
            }
            return interpret(data)
        } catch is CancellationError {
            return .failed("已取消检查。")
        } catch let error as URLError {
            switch error.code {
            case .timedOut:
                return .failed("更新源响应超时（\(host)）。")
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return .failed("网络不可用，暂时无法检查更新。")
            default:
                return .failed("暂时连不上更新源（\(host)）。")
            }
        } catch {
            return .failed("暂时连不上更新源（\(host)）。")
        }
    }

    private nonisolated static func interpret(_ data: Data) -> UpdateLoadOutcome {
        let feed: UpdateFeed
        do {
            feed = try JSONDecoder().decode(UpdateFeed.self, from: data)
        } catch {
            return .failed("更新源不是可识别的 appcast.json。")
        }
        if let schema = feed.version, schema != 1 {
            return .failed("不认识的更新源版本（\(schema)）。")
        }
        if feed.items.isEmpty {
            return .failed("更新源里没有发布条目。")
        }
        let current = AppVersion.current
        var sawValid = false
        var best: (AppVersion, UpdateFeedItem)?
        for item in feed.items {
            guard let version = AppVersion.parse(version: item.version, build: item.build) else { continue }
            sawValid = true
            guard version > current else { continue }
            if let existing = best {
                if version > existing.0 {
                    best = (version, item)
                }
            } else {
                best = (version, item)
            }
        }
        guard sawValid else {
            return .failed("更新源里的版本号无法识别。")
        }
        guard let best else { return .upToDate }
        return .available(UpdateRelease(item: best.1))
    }

    private nonisolated static func notFoundMessage(host: String) -> String {
        if host == "api.github.com" || host == "github.com" {
            return "找不到更新源（HTTP 404）。私有仓库的 GitHub 地址在未登录时也会返回 404，请改用公开的 appcast.json。"
        }
        return "找不到更新源（HTTP 404）。请确认地址指向公开的 appcast.json。"
    }
}
