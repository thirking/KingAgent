import Foundation

/// Recognizes the image shapes remote agents put in a tool result.
///
/// Two providers, two spellings of the same idea:
/// - Claude: `{"type":"image","source":{"type":"base64","media_type":"image/png","data":"…"}}`
/// - Grok:   `{"ImageContent":{"data":"…"}}` — no media type at all.
///
/// Both used to fall through to the generic JSON-stringify branch, which dumped the
/// whole base64 payload into the transcript as text.
enum ImagePayload {
    /// Decode an image out of one tool-result block, or nil when the block is not one.
    static func image(from block: [String: Any]) -> AttachedImage? {
        if let image = image(fromBlock: block) { return image }
        // Some paths hand the payload over already serialized — `grok --single` reports
        // `rawOutput` as a JSON string — so the block has to be re-read as text before it
        // is written off as an ordinary value.
        if let text = block["text"] as? String, let nested = jsonObject(text) {
            return image(fromBlock: nested)
        }
        return nil
    }

    private static func image(fromBlock block: [String: Any]) -> AttachedImage? {
        if let base64 = claudeBase64(block) {
            return make(fromBase64: base64, declaredMediaType: claudeMediaType(block))
        }
        if let base64 = grokBase64(block) {
            // Grok declares nothing, so the bytes have to identify themselves.
            return make(fromBase64: base64, declaredMediaType: nil)
        }
        // Grok's ACP result wraps every part one level down: a tool result is
        // `{content: {content: {type: "image", …}}}`, so unwrap and inspect the payload itself.
        if let payload = block["content"] as? [String: Any] {
            return image(fromBlock: payload) ?? image(fromPayload: payload)
        }
        return nil
    }

    private static func image(fromPayload payload: [String: Any]) -> AttachedImage? {
        if let parts = payload["content"] as? [[String: Any]] {
            for part in parts {
                if let nested = part["content"] as? [String: Any],
                   let image = image(fromBlock: nested) ?? image(fromPayload: nested) {
                    return image
                }
            }
        }
        if payload["type"] as? String == "image", let data = payload["data"] as? String {
            return make(fromBase64: data, declaredMediaType: payload["mimeType"] as? String)
        }
        return nil
    }

    /// Read a string as a JSON object when it is one. Callers that may hold a serialized
    /// payload use this to look inside instead of treating the whole string as opaque text.
    static func jsonObject(_ text: String) -> [String: Any]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// Build an attachment, letting the leading bytes win over any declared type.
    /// A mislabeled payload then still decodes instead of failing in NSImage.
    static func make(fromBase64 base64: String, declaredMediaType: String?) -> AttachedImage? {
        guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
              !data.isEmpty else { return nil }
        let sniffed = mediaType(fromMagicBytes: data)
        let mediaType = sniffed ?? declaredMediaType ?? "image/png"
        return AttachedImage(
            data: data,
            mediaType: mediaType,
            fileExtension: fileExtension(forMediaType: mediaType)
        )
    }

    static func fileExtension(forMediaType mediaType: String) -> String {
        switch mediaType.lowercased() {
        case "image/jpeg", "image/jpg": return "jpg"
        case "image/gif": return "gif"
        case "image/webp": return "webp"
        case "image/heic", "image/heif": return "heic"
        case "image/tiff": return "tiff"
        case "image/bmp": return "bmp"
        default: return "png"
        }
    }

    /// Identify a raster format from its signature. Nil when nothing matches, which
    /// leaves the caller free to trust a declared media type instead.
    static func mediaType(fromMagicBytes data: Data) -> String? {
        let bytes = [UInt8](data.prefix(12))
        guard bytes.count >= 4 else { return nil }
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if bytes.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "image/gif" }
        if bytes.starts(with: [0x42, 0x4D]) { return "image/bmp" }
        if bytes.starts(with: [0x49, 0x49, 0x2A, 0x00]) || bytes.starts(with: [0x4D, 0x4D, 0x00, 0x2A]) {
            return "image/tiff"
        }
        if bytes.count >= 12,
           bytes.starts(with: [0x52, 0x49, 0x46, 0x46]),
           Array(bytes[8..<12]) == [0x57, 0x45, 0x42, 0x50] {
            return "image/webp"
        }
        // HEIC/HEIF: ISO-BMFF `ftyp` box with a known brand.
        if bytes.count >= 12, Array(bytes[4..<8]) == [0x66, 0x74, 0x79, 0x70] {
            let brand = String(decoding: bytes[8..<12], as: UTF8.self)
            if ["heic", "heix", "hevc", "hevx", "mif1", "msf1"].contains(brand) {
                return "image/heic"
            }
        }
        return nil
    }

    private static func claudeBase64(_ block: [String: Any]) -> String? {
        guard block["type"] as? String == "image",
              let source = block["source"] as? [String: Any],
              source["type"] as? String == "base64" else { return nil }
        return source["data"] as? String
    }

    private static func claudeMediaType(_ block: [String: Any]) -> String? {
        (block["source"] as? [String: Any])?["media_type"] as? String
    }

    /// Grok hands back `{"ImageContent":{"data":"…"}}` — sometimes bare, sometimes
    /// wrapped in an `output`/`content` object, so both levels are checked.
    private static func grokBase64(_ block: [String: Any]) -> String? {
        for candidate in [
            block["ImageContent"],
            (block["output"] as? [String: Any])?["ImageContent"],
            (block["content"] as? [String: Any])?["ImageContent"],
        ] {
            if let payload = candidate as? [String: Any], let data = payload["data"] as? String {
                return data
            }
        }
        return nil
    }
}
