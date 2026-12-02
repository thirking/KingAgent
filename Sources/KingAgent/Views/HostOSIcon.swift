import AppKit
import SwiftUI

/// Draws the mark for a detected remote platform. Linux — and any host that has
/// not been probed yet — falls back to the generic server symbol.
@MainActor
struct HostOSIcon: View {
    let os: RemoteOSKind?
    var size: CGFloat = 14

    /// Loaded once: the set of platform marks is fixed and tiny.
    private static let images: [String: NSImage] = {
        var loaded: [String: NSImage] = [:]
        for name in ["MacOS", "Windows"] {
            guard let url = AppResources.bundle.url(forResource: name, withExtension: "pdf"),
                  let image = NSImage(contentsOf: url) else { continue }
            // The assets are vector PDFs. AppKit-backed hosts draw the NSImage at
            // its own size and ignore the SwiftUI frame, so it has to carry a
            // point size.
            image.size = NSSize(width: 24, height: 24)
            loaded[name] = image
        }
        return loaded
    }()

    var body: some View {
        if let name = Self.assetName(for: os), let image = Self.images[name] {
            Image(nsImage: image)
                .renderingMode(.template)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
        } else {
            Image(systemName: "server.rack")
                .frame(width: size, height: size)
        }
    }

    private static func assetName(for os: RemoteOSKind?) -> String? {
        switch os {
        case .macOS: return "MacOS"
        case .windows: return "Windows"
        case .linux, nil: return nil
        }
    }
}
