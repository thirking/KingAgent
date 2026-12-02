import Foundation

/// Posted by the long-lived `SSHClient` when an ordinary command shows the multiplexed
/// session itself is gone. The probe path does not post this — the caller already knows.
enum SSHLinkNotification {
    static let name = Notification.Name("KingAgentSSHTransportFailed")
    static let hostID = "hostID"
    static let reason = "reason"
}

/// Distinguishes "the remote command failed" from "ssh never reached the host".
/// A live agent session shares the ControlMaster; only the second kind may drop it.
enum SSHTransportFailure {
    /// Phrases OpenSSH prints when the TCP session or the control socket is unusable.
    /// Kept specific so a remote program that mentions a timeout does not look like a dead link.
    private static let markers = [
        "connection reset",
        "connection closed",
        "connection refused",
        "connection timed out",
        "connection aborted",
        "operation timed out",
        "broken pipe",
        "no route to host",
        "network is unreachable",
        "network unreachable",
        "control socket",
        "kex_exchange_identification",
        "ssh_exchange_identification",
        "timeout, server not responding",
        "software caused connection abort",
        "communicating with port",
    ]

    static func matches(exit: Int32, stderr: String) -> Bool {
        let text = stderr.lowercased()
        return markers.contains { text.contains($0) }
    }

    static func summary(_ stderr: String) -> String {
        let line = stderr
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        let text = line ?? "连接已断开"
        if text.count <= 160 { return text }
        return String(text.prefix(159)) + "…"
    }
}

/// Sidebar dot for one host. A failure has to stay red when that host is not selected;
/// `ConnectionStatus` on the open conversation used to be the only place a failure lived.
enum HostLinkPhase: Equatable, Sendable {
    case idle
    case connecting
    case connected
    case failed(String)
}

enum HostLinkStatus {
    static func resolve(
        isSelected: Bool,
        isConnected: Bool,
        isConnecting: Bool,
        failure: String?,
        selected: HostLinkPhase
    ) -> HostLinkPhase {
        if isConnected { return .connected }
        if isConnecting { return .connecting }
        if let failure, !failure.isEmpty { return .failed(failure) }
        if isSelected { return selected }
        return .idle
    }
}
