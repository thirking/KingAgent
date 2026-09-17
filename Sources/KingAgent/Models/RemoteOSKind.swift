import Foundation

/// Platform of a remote host, probed once when the SSH connection comes up and
/// then cached on the host profile so the sidebar can label it offline.
enum RemoteOSKind: String, Codable, Sendable {
    case macOS
    case windows
    case linux
}
