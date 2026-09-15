import AppKit
import SwiftUI

/// Draws an agent's bundled brand mark, falling back to its SF Symbol.
@MainActor
struct AgentKindIcon: View {
    let kind: AgentKind
    var size: CGFloat = 16

    /// Loaded once: the set of brand marks is fixed and tiny.
    private static let images: [String: NSImage] = {
        var loaded: [String: NSImage] = [:]
        for kind in AgentKind.allCases {
            guard let name = kind.brandIcon?.name,
                  let url = Bundle.module.url(forResource: name, withExtension: "png"),
                  let image = NSImage(contentsOf: url) else { continue }
            // The assets are 192px. AppKit-backed hosts (a Picker's popup button,
            // its menu items) draw the NSImage at its own size and ignore the
            // SwiftUI frame, so it has to carry a point size or it renders at 192pt.
            image.size = NSSize(width: 16, height: 16)
            loaded[name] = image
        }
        return loaded
    }()

    var body: some View {
        if let brand = kind.brandIcon, let image = Self.images[brand.name] {
            Image(nsImage: image)
                .renderingMode(brand.isColored ? .original : .template)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
        } else {
            Image(systemName: kind.systemImage)
                .frame(width: size, height: size)
        }
    }
}
