import AppKit
import Combine
@preconcurrency import UserNotifications

/// 侧边栏上一条对话需要用户回头看的原因。有未回答的提问时，界面优先画提问。
enum ConversationAttention: String, Equatable, Sendable {
    case done
    case ask
    case error

    var label: String {
        switch self {
        case .done: return "已完成"
        case .ask: return "等待回答"
        case .error: return "出错"
        }
    }
}

enum AgentNotificationUserInfo {
    static let conversationID = "conversationID"
}

/// 完成 / 提问 / 出错三种系统通知的开关。缺省都开。
@MainActor
final class NotificationPreferences: ObservableObject {
    static let shared = NotificationPreferences()

    @Published var notifyOnDone: Bool {
        didSet { UserDefaults.standard.set(notifyOnDone, forKey: Key.done) }
    }
    @Published var notifyOnAsk: Bool {
        didSet { UserDefaults.standard.set(notifyOnAsk, forKey: Key.ask) }
    }
    @Published var notifyOnError: Bool {
        didSet { UserDefaults.standard.set(notifyOnError, forKey: Key.error) }
    }

    private init() {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [
            Key.done: true,
            Key.ask: true,
            Key.error: true,
        ])
        notifyOnDone = defaults.bool(forKey: Key.done)
        notifyOnAsk = defaults.bool(forKey: Key.ask)
        notifyOnError = defaults.bool(forKey: Key.error)
    }

    func allows(_ kind: ConversationAttention) -> Bool {
        switch kind {
        case .done: return notifyOnDone
        case .ask: return notifyOnAsk
        case .error: return notifyOnError
        }
    }

    private enum Key {
        static let done = "KingAgent.notify.done"
        static let ask = "KingAgent.notify.ask"
        static let error = "KingAgent.notify.error"
    }
}

/// 系统通知、程序坞角标和 Dock 跳动。
///
/// `UNUserNotificationCenter` 只认带 bundle id 的 `.app`。`swift run` 和停止测试编出来的
/// 裸二进制没有 bundle，调用 `current()` 会直接抛 Objective-C 异常，所以这里先判断再调用。
/// 程序坞角标和 `requestUserAttention` 不依赖通知权限，打包应用和 `swift run` 都能用。
@MainActor
final class AgentNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AgentNotifier()

    private var onOpen: ((UUID) -> Void)?
    private var authorizationTask: Task<Bool, Never>?
    private var notificationsBroken = false

    private override init() {
        super.init()
    }

    /// 当前这轮该不该打扰用户：人正在看这条对话，并且应用在前台时不打扰。
    static func shouldNotify(conversationIsSelected: Bool, appIsActive: Bool) -> Bool {
        !(conversationIsSelected && appIsActive)
    }

    /// 测试进程不是 KingAgent，也不在 `.app` 里。当作「正在前台看这条对话」，避免摸 NSApp。
    static var hostIsActiveApp: Bool {
        guard isInteractiveApp else { return true }
        return NSApp.isActive
    }

    /// 打包后的应用，或 `swift run` 的 KingAgent 进程。停止测试那份二进制两者都不是。
    static var isInteractiveApp: Bool {
        ProcessInfo.processInfo.processName == "KingAgent" || supportsUserNotifications
    }

    /// 有 bundle id 的 `.app` 才能发 UserNotifications。`scripts/package_app.sh` 会写上这个 id。
    static var supportsUserNotifications: Bool {
        let bundle = Bundle.main
        guard bundle.bundleURL.pathExtension.caseInsensitiveCompare("app") == .orderedSame else { return false }
        guard let identifier = bundle.bundleIdentifier, !identifier.isEmpty else { return false }
        return true
    }

    func install(openConversation: @escaping (UUID) -> Void) {
        onOpen = openConversation
        guard Self.supportsUserNotifications else { return }
        UNUserNotificationCenter.current().delegate = self
    }

    func notify(kind: ConversationAttention, conversationID: UUID, title: String, body: String) {
        guard Self.isInteractiveApp else { return }
        guard NotificationPreferences.shared.allows(kind) else { return }
        if kind == .ask {
            // 应用已经在前台时这是空操作；在别的应用里时 Dock 图标跳一下。
            _ = NSApp.requestUserAttention(.informationalRequest)
        }
        guard Self.supportsUserNotifications, !notificationsBroken else { return }
        let title = Self.clip(title, limit: 80)
        let body = Self.clip(body, limit: 180)
        Task { await self.post(kind: kind, conversationID: conversationID, title: title, body: body) }
    }

    func updateAskBadge(count: Int) {
        guard Self.isInteractiveApp else { return }
        NSApp.dockTile.badgeLabel = count > 0 ? String(count) : nil
    }

    func withdraw(conversationID: UUID) {
        guard Self.supportsUserNotifications else { return }
        let id = conversationID.uuidString
        UNUserNotificationCenter.current().getDeliveredNotifications { notifications in
            let matches = notifications.compactMap { note -> String? in
                guard note.request.content.userInfo[AgentNotificationUserInfo.conversationID] as? String == id else {
                    return nil
                }
                return note.request.identifier
            }
            guard !matches.isEmpty else { return }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: matches)
        }
    }

    func openConversation(_ id: UUID) {
        withdraw(conversationID: id)
        onOpen?(id)
    }

    private func post(kind: ConversationAttention, conversationID: UUID, title: String, body: String) async {
        guard await ensureAuthorized() else { return }
        let content = UNMutableNotificationContent()
        content.title = title.isEmpty ? "KingAgent" : title
        content.subtitle = kind.label
        content.body = body.isEmpty ? kind.label : body
        content.sound = .default
        content.threadIdentifier = conversationID.uuidString
        content.userInfo = [AgentNotificationUserInfo.conversationID: conversationID.uuidString]
        let request = UNNotificationRequest(
            identifier: "\(conversationID.uuidString).\(kind.rawValue).\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            // 系统拒绝这一条就丢掉。权限还在，下一轮再试。
        }
    }

    /// 每次都重读系统状态：用户后来在系统设置里打开通知，下一轮就能发出去。
    /// 还没决定过时只弹一次，避免连续几条事件叠好几个授权框。
    private func ensureAuthorized() async -> Bool {
        if notificationsBroken { return false }
        let center = UNUserNotificationCenter.current()
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .denied:
            return false
        case .notDetermined:
            if let authorizationTask { return await authorizationTask.value }
            let task = Task { @MainActor in
                do {
                    return try await UNUserNotificationCenter.current()
                        .requestAuthorization(options: [.alert, .sound])
                } catch {
                    self.notificationsBroken = true
                    return false
                }
            }
            authorizationTask = task
            return await task.value
        @unknown default:
            return false
        }
    }

    private static func clip(_ text: String, limit: Int) -> String {
        let flat = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard flat.count > limit else { return flat }
        return String(flat.prefix(limit - 1)) + "…"
    }

    /// 前台也要出横幅：人可能正看着另一条对话。完成处理必须在主线程上，系统会在这条回调里碰 UI。
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let raw = response.notification.request.content.userInfo[AgentNotificationUserInfo.conversationID] as? String
        let conversationID = raw.flatMap(UUID.init(uuidString:))
        // 系统在主线程调用这里，完成回调也必须在主线程上跑，否则点通知会崩。
        nonisolated(unsafe) let completionHandler = completionHandler
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                if let conversationID {
                    AgentNotifier.shared.openConversation(conversationID)
                }
                completionHandler()
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let conversationID {
                        AgentNotifier.shared.openConversation(conversationID)
                    }
                    completionHandler()
                }
            }
        }
    }
}
