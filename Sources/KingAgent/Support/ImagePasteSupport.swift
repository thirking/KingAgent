import AppKit
import Foundation

enum ImagePasteSupport {
    private static let maxPixel: CGFloat = 2048
    private static let preferPNGUnder = 800_000

    /// True when the pasteboard carries screenshot/binary image bytes or image files.
    /// Used to decide whether to intercept paste instead of letting NSTextView insert a file attachment.
    static func pasteboardHasImagePayload(_ pasteboard: NSPasteboard) -> Bool {
        if pasteboard.data(forType: .png) != nil || pasteboard.data(forType: .tiff) != nil {
            return true
        }
        if let types = pasteboard.types {
            let imageTypes: Set<NSPasteboard.PasteboardType> = [
                .png,
                .tiff,
                .init("public.jpeg"),
                .init("public.jpg"),
                .init("public.heic"),
                .init("public.heif"),
                .init("public.webp"),
                .init("com.apple.pict"),
                .init("com.adobe.pdf"),
                .fileURL,
            ]
            if !types.isEmpty, !imageTypes.isDisjoint(with: types) {
                return true
            }
        }
        if !fileURLs(from: pasteboard).isEmpty {
            return true
        }
        if NSImage(pasteboard: pasteboard) != nil {
            return true
        }
        return false
    }

    /// Read clipboard images: image files first (Finder copy), then binary screenshots.
    static func images(from pasteboard: NSPasteboard) -> [AttachedImage] {
        var result: [AttachedImage] = []

        for url in fileURLs(from: pasteboard) where isImageExtension(url.pathExtension) {
            if let attached = makeAttached(fromFileAt: url) {
                result.append(attached)
            }
        }
        if !result.isEmpty {
            return result
        }

        // Screenshots / "Copy Image" — try NSImage first, then raw PNG/TIFF.
        if let img = NSImage(pasteboard: pasteboard), let attached = makeAttached(from: img) {
            return [attached]
        }
        if let data = pasteboard.data(forType: .png),
           let img = NSImage(data: data),
           let attached = makeAttached(from: img) {
            return [attached]
        }
        if let data = pasteboard.data(forType: .tiff),
           let img = NSImage(data: data),
           let attached = makeAttached(from: img) {
            return [attached]
        }
        for type in pasteboard.types ?? [] where type.rawValue.hasPrefix("public.") {
            let name = type.rawValue.lowercased()
            guard name.contains("png") || name.contains("jpeg") || name.contains("tiff") || name.contains("heic") else {
                continue
            }
            if let data = pasteboard.data(forType: type),
               let img = NSImage(data: data),
               let attached = makeAttached(from: img) {
                return [attached]
            }
        }
        return []
    }

    static func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        var urls: [URL] = []
        if let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            urls.append(contentsOf: objects)
        }
        if urls.isEmpty, let str = pasteboard.string(forType: .fileURL), let url = URL(string: str) {
            urls.append(url)
        }
        // Some sources publish multiple file URLs as newline-separated strings.
        if urls.isEmpty,
           let str = pasteboard.string(forType: .init("public.file-url")),
           let url = URL(string: str) {
            urls.append(url)
        }
        return urls
    }

    static func isImageExtension(_ ext: String) -> Bool {
        ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tiff", "tif", "bmp"].contains(ext.lowercased())
    }

    /// Load an image file from disk and normalize to png/jpeg attachment bytes.
    static func makeAttached(fromFileAt url: URL) -> AttachedImage? {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        // Prefer decoding via NSImage (handles HEIC/WebP on modern macOS).
        if let img = NSImage(contentsOf: url), let attached = makeAttached(from: img) {
            return attached
        }
        // Fallback: raw bytes that are already a common raster format.
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        if let img = NSImage(data: data), let attached = makeAttached(from: img) {
            return attached
        }
        return nil
    }

    /// Downscale to maxPixel, prefer small PNG, fall back to JPEG.
    static func makeAttached(from image: NSImage) -> AttachedImage? {
        guard let tiff = image.tiffRepresentation,
              var rep = NSBitmapImageRep(data: tiff) else { return nil }

        let longest = max(rep.pixelsWide, rep.pixelsHigh)
        if longest > Int(maxPixel), longest > 0 {
            let scale = maxPixel / CGFloat(longest)
            let size = NSSize(
                width: max(1, CGFloat(rep.pixelsWide) * scale),
                height: max(1, CGFloat(rep.pixelsHigh) * scale)
            )
            if let scaled = scaleBitmap(rep, to: size) {
                rep = scaled
            }
        }

        if let png = rep.representation(using: .png, properties: [:]), png.count <= preferPNGUnder {
            return AttachedImage(data: png, mediaType: "image/png", fileExtension: "png")
        }
        if let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) {
            return AttachedImage(data: jpeg, mediaType: "image/jpeg", fileExtension: "jpg")
        }
        if let png = rep.representation(using: .png, properties: [:]) {
            return AttachedImage(data: png, mediaType: "image/png", fileExtension: "png")
        }
        return nil
    }

    private static func scaleBitmap(_ rep: NSBitmapImageRep, to size: NSSize) -> NSBitmapImageRep? {
        let w = Int(size.width.rounded())
        let h = Int(size.height.rounded())
        guard w > 0, h > 0,
              let out = NSBitmapImageRep(
                  bitmapDataPlanes: nil,
                  pixelsWide: w,
                  pixelsHigh: h,
                  bitsPerSample: 8,
                  samplesPerPixel: 4,
                  hasAlpha: true,
                  isPlanar: false,
                  colorSpaceName: .deviceRGB,
                  bytesPerRow: 0,
                  bitsPerPixel: 0
              ) else { return nil }

        let srcImage = NSImage(size: NSSize(width: rep.pixelsWide, height: rep.pixelsHigh))
        srcImage.addRepresentation(rep)
        NSGraphicsContext.saveGraphicsState()
        guard let ctx = NSGraphicsContext(bitmapImageRep: out) else {
            NSGraphicsContext.restoreGraphicsState()
            return nil
        }
        NSGraphicsContext.current = ctx
        srcImage.draw(
            in: NSRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)),
            from: .zero,
            operation: .copy,
            fraction: 1
        )
        ctx.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        return out
    }

    static func nsImage(from image: AttachedImage) -> NSImage? {
        NSImage(data: image.data)
    }

    /// Put an attachment onto the system clipboard (right-click 拷贝图片).
    /// Publishes both TIFF and PNG so any receiving app finds a format it reads.
    static func copyToPasteboard(_ image: AttachedImage) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard let nsImage = nsImage(from: image), let tiff = nsImage.tiffRepresentation else { return }
        pasteboard.setData(tiff, forType: .tiff)
        if let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            pasteboard.setData(png, forType: .png)
        }
    }
}
