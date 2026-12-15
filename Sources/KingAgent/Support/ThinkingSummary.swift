import Foundation

/// 从思考 / 推理原文提炼单行摘要，供主对话流式思考行与子代理思考行直接展示。
///
/// 不改动持久化存储的原始 `thinking` 文本，只做纯函数清洗与提炼：
/// 1. 跳过代码围栏与纯装饰分隔行，按空行及显式标题（`# ...` 或独立粗体行 `**...**`）切分段落；
/// 2. 优先展示当前最新一段：若最新一段是紧跟在显式标题后的首段正文（如 Codex reasoning summary
///    的「`**标题**` + 说明」形态），取该标题作为简洁摘要；若后续已推进到多段正文，取最新正文段；
/// 3. 剥离常见 Markdown 装饰符（标题井号、引用、列表前缀、链接、行内代码、粗体/斜体/删除线），
///    保留代码标识符中的下划线与算术/通配星号，将空白折叠为单行并按字符上限截断。
enum ThinkingSummary: Sendable {
    static let defaultMaxLength = 160
    private static let maxStandaloneBoldHeadingLength = 80

    /// 原始思考文本是否包含除空白外的任意内容。
    static func hasContent(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 提取单行思考摘要；空白或仅含 Markdown 装饰符时返回 `nil`。
    static func extract(_ text: String, maxLength: Int = defaultMaxLength) -> String? {
        guard maxLength > 0, hasContent(text) else { return nil }

        var rawBlocks: [RawBlock] = []
        var firstCodeFallback: String? = nil
        var currentProseLines: [Substring] = []
        var activeFence: Fence? = nil

        func flushProse() {
            guard !currentProseLines.isEmpty else { return }
            rawBlocks.append(.prose(currentProseLines))
            currentProseLines.removeAll(keepingCapacity: true)
        }

        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = trimHorizontalWhitespace(rawLine)

            if let fence = activeFence {
                if isClosingFence(trimmed, matching: fence) {
                    activeFence = nil
                } else if firstCodeFallback == nil, !trimmed.isEmpty, !isPureDecoration(trimmed) {
                    firstCodeFallback = collapseWhitespace(String(trimmed))
                }
                continue
            }

            if let fence = openingFence(trimmed) {
                flushProse()
                activeFence = fence
                continue
            }

            if trimmed.isEmpty || isPureDecoration(trimmed) {
                flushProse()
                continue
            }

            if let rawHeading = matchATXHeadingContent(trimmed) {
                flushProse()
                rawBlocks.append(.atxHeading(rawHeading))
                continue
            }

            if let heading = parseStandaloneBoldHeading(String(trimmed)) {
                flushProse()
                rawBlocks.append(.resolvedHeading(heading))
                continue
            }

            currentProseLines.append(trimmed)
        }
        flushProse()

        // 仅从末尾逆序清洗真正可能被展示的最后 1–2 个块，避免流式长思考时每帧重洗全部历史段落。
        var selected: String? = nil
        var index = rawBlocks.count - 1
        while index >= 0 {
            if let last = resolveBlock(rawBlocks[index]) {
                if !last.isHeading {
                    var prevIndex = index - 1
                    while prevIndex >= 0 {
                        if let prev = resolveBlock(rawBlocks[prevIndex]) {
                            selected = prev.isHeading ? prev.text : last.text
                            break
                        }
                        prevIndex -= 1
                    }
                    if selected == nil {
                        selected = last.text
                    }
                } else {
                    selected = last.text
                }
                break
            }
            index -= 1
        }

        guard let chosen = selected ?? firstCodeFallback else { return nil }
        let normalized = collapseWhitespace(chosen)
        guard !normalized.isEmpty else { return nil }
        return truncate(normalized, maxLength: maxLength)
    }

    // MARK: - Block Parsing

    private struct Block {
        let text: String
        let isHeading: Bool
    }

    private enum RawBlock {
        case atxHeading(Substring)
        case resolvedHeading(String)
        case prose([Substring])
    }

    private struct Fence {
        let marker: Character
        let count: Int
    }

    private static func resolveBlock(_ raw: RawBlock) -> Block? {
        switch raw {
        case .resolvedHeading(let text):
            return text.isEmpty ? nil : Block(text: text, isHeading: true)
        case .atxHeading(let content):
            let cleaned = cleanATXHeadingContent(content)
            return cleaned.isEmpty ? nil : Block(text: cleaned, isHeading: true)
        case .prose(let lines):
            var cleanedLines: [String] = []
            cleanedLines.reserveCapacity(lines.count)
            for line in lines {
                let cleaned = cleanProseLine(String(line))
                if !cleaned.isEmpty {
                    cleanedLines.append(cleaned)
                }
            }
            guard !cleanedLines.isEmpty else { return nil }
            let joined = collapseWhitespace(cleanedLines.joined(separator: " "))
            return joined.isEmpty ? nil : Block(text: joined, isHeading: false)
        }
    }

    private static func trimHorizontalWhitespace(_ input: Substring) -> Substring {
        var slice = input.drop(while: { $0.isWhitespace })
        while let last = slice.last, last.isWhitespace {
            slice = slice.dropLast()
        }
        return slice
    }

    private static func openingFence(_ trimmed: Substring) -> Fence? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let count = trimmed.prefix(while: { $0 == first }).count
        guard count >= 3 else { return nil }
        let rest = trimmed.dropFirst(count)
        if first == "`", rest.contains("`") { return nil }
        return Fence(marker: first, count: count)
    }

    private static func isClosingFence(_ trimmed: Substring, matching fence: Fence) -> Bool {
        guard trimmed.first == fence.marker else { return false }
        let count = trimmed.prefix(while: { $0 == fence.marker }).count
        guard count >= fence.count else { return false }
        return trimmed.dropFirst(count).allSatisfy(\.isWhitespace)
    }

    private static func isPureDecoration<S: StringProtocol>(_ trimmed: S) -> Bool {
        trimmed.allSatisfy { ch in
            ch.isWhitespace || ch == "-" || ch == "*" || ch == "_" || ch == "="
                || ch == "#" || ch == ">" || ch == "`" || ch == "~" || ch == "|"
        }
    }

    /// 识别 ATX 标题行前缀：`# Title` .. `###### Title ##`（要求井号后跟空白，避免误伤 `#14` 等编号）。
    private static func matchATXHeadingContent(_ trimmed: Substring) -> Substring? {
        guard trimmed.first == "#" else { return nil }
        let hashes = trimmed.prefix(while: { $0 == "#" })
        guard hashes.count >= 1, hashes.count <= 6 else { return nil }
        let afterHashes = trimmed[hashes.endIndex...]
        guard let firstAfter = afterHashes.first, firstAfter.isWhitespace else { return nil }
        return trimHorizontalWhitespace(afterHashes)
    }

    private static func cleanATXHeadingContent(_ rawContent: Substring) -> String {
        var content = String(rawContent)
        // 仅含井号（如 `## ###`）按 CommonMark 视为空标题。
        guard let lastNonHash = content.lastIndex(where: { $0 != "#" }) else {
            return ""
        }
        // 去掉行尾对称装饰井号（须以空白分隔，避免误伤 `C#`）。
        let trailingStart = content.index(after: lastNonHash)
        if trailingStart < content.endIndex, content[lastNonHash].isWhitespace {
            content = String(content[..<trailingStart]).trimmingCharacters(in: .whitespaces)
        }
        return cleanInline(content)
    }

    /// 独立粗体小标题（常见于 Codex reasoning summary，如 `**Inspecting the codebase**`）。
    private static func parseStandaloneBoldHeading(_ trimmed: String) -> String? {
        let delimiter: String
        if trimmed.hasPrefix("**"), trimmed.hasSuffix("**"), trimmed.count > 4 {
            delimiter = "**"
        } else if trimmed.hasPrefix("__"), trimmed.hasSuffix("__"), trimmed.count > 4 {
            delimiter = "__"
        } else {
            return nil
        }
        let innerStart = trimmed.index(trimmed.startIndex, offsetBy: 2)
        let innerEnd = trimmed.index(trimmed.endIndex, offsetBy: -2)
        let inner = String(trimmed[innerStart..<innerEnd])
        // 排除 `**A** and **B**` 这类包含多段粗体的普通句子。
        guard !inner.contains(delimiter) else { return nil }
        let cleaned = cleanInline(inner)
        guard !cleaned.isEmpty, cleaned.count <= maxStandaloneBoldHeadingLength else { return nil }
        return cleaned
    }

    private static func cleanProseLine(_ trimmed: String) -> String {
        let stripped = stripBlockPrefixes(trimmed)
        guard !stripped.isEmpty, !isPureDecoration(stripped) else { return "" }
        return cleanInline(stripped)
    }

    /// 剥离行首引用符（`>`）、无序/有序列表前缀及任务清单勾选框。
    private static func stripBlockPrefixes(_ input: String) -> String {
        var current = input[...]
        while true {
            current = dropLeadingSpaces(current)
            guard let first = current.first else { break }

            if first == ">" {
                current = current.dropFirst()
                continue
            }

            if first == "-" || first == "*" || first == "+" || first == "•" {
                let afterMarker = current.dropFirst()
                if afterMarker.isEmpty || afterMarker.first?.isWhitespace == true {
                    current = dropLeadingSpaces(afterMarker)
                    current = stripTaskCheckbox(current)
                    continue
                }
            }

            if first.isASCII && first.isNumber {
                let digits = current.prefix(while: { $0.isASCII && $0.isNumber })
                let afterDigits = current[digits.endIndex...]
                if let punct = afterDigits.first, punct == "." || punct == ")" {
                    let afterPunct = afterDigits.dropFirst()
                    if afterPunct.isEmpty || afterPunct.first?.isWhitespace == true {
                        current = dropLeadingSpaces(afterPunct)
                        current = stripTaskCheckbox(current)
                        continue
                    }
                }
            }

            break
        }
        return String(current)
    }

    private static func stripTaskCheckbox(_ input: Substring) -> Substring {
        guard input.count >= 3 else { return input }
        let i0 = input.startIndex
        let i1 = input.index(after: i0)
        let i2 = input.index(after: i1)
        guard input[i0] == "[",
              input[i1] == " " || input[i1] == "x" || input[i1] == "X",
              input[i2] == "]" else {
            return input
        }
        let after = input.index(after: i2)
        if after == input.endIndex || input[after].isWhitespace {
            return dropLeadingSpaces(input[after...])
        }
        return input
    }

    private static func dropLeadingSpaces(_ input: Substring) -> Substring {
        input.drop(while: { $0.isWhitespace })
    }

    // MARK: - Inline Markdown Cleanup

    private static func cleanInline(_ text: String) -> String {
        let withoutLinks = stripLinksOutsideCode(text)
        let unwrapped = unwrapCodeAndStripEmphasis(withoutLinks)
        return collapseWhitespace(unwrapped)
    }

    /// 将代码片段外的 `[label](url)` / `![alt](url)` 替换为可见文本，保留代码内与普通方括号（如 `array[0]`）。
    private static func stripLinksOutsideCode(_ input: String) -> String {
        var out = ""
        out.reserveCapacity(input.count)
        var i = input.startIndex

        while i < input.endIndex {
            if input[i] == "`" {
                let tickStart = i
                var tickCount = 0
                while i < input.endIndex, input[i] == "`" {
                    tickCount += 1
                    i = input.index(after: i)
                }
                if let closeEnd = findClosingBackticks(in: input, from: i, count: tickCount) {
                    out.append(contentsOf: input[tickStart..<closeEnd])
                    i = closeEnd
                } else {
                    out.append(contentsOf: input[tickStart...])
                    break
                }
                continue
            }

            let isImage = input[i] == "!"
                && input.index(after: i) < input.endIndex
                && input[input.index(after: i)] == "["
            if isImage || input[i] == "[" {
                let bracketStart = isImage ? input.index(after: i) : i
                if let match = matchLink(in: input, bracketStart: bracketStart) {
                    out.append(contentsOf: stripLinksOutsideCode(String(match.label)))
                    i = match.end
                    continue
                }
            }

            out.append(input[i])
            i = input.index(after: i)
        }
        return out
    }

    private static func matchLink(
        in input: String,
        bracketStart: String.Index
    ) -> (label: Substring, end: String.Index)? {
        var j = input.index(after: bracketStart)
        var labelEnd: String.Index? = nil
        while j < input.endIndex {
            if input[j] == "`" {
                var tickCount = 0
                while j < input.endIndex, input[j] == "`" {
                    tickCount += 1
                    j = input.index(after: j)
                }
                if let closeEnd = findClosingBackticks(in: input, from: j, count: tickCount) {
                    j = closeEnd
                    continue
                } else {
                    return nil
                }
            }
            if input[j] == "]" {
                labelEnd = j
                break
            }
            j = input.index(after: j)
        }
        guard let closeBracket = labelEnd else { return nil }
        let openParen = input.index(after: closeBracket)
        guard openParen < input.endIndex, input[openParen] == "(" else { return nil }

        var k = input.index(after: openParen)
        var parenDepth = 1
        while k < input.endIndex {
            let ch = input[k]
            if ch == "(" {
                parenDepth += 1
            } else if ch == ")" {
                parenDepth -= 1
                if parenDepth == 0 {
                    let label = input[input.index(after: bracketStart)..<closeBracket]
                    return (label, input.index(after: k))
                }
            }
            k = input.index(after: k)
        }
        return nil
    }

    /// 先用无冲突占位符保护行内代码（脱去反引号但不破坏代码内 `_` / `*`），
    /// 再对整句剥离跨代码片段的粗体/斜体/删除线，最后还原代码字面量。
    private static func unwrapCodeAndStripEmphasis(_ input: String) -> String {
        guard input.contains("`") else {
            return stripEmphasis(input)
        }

        var marker = "\u{E000}"
        while input.contains(marker) {
            marker.append("\u{E000}")
        }

        var spans: [String] = []
        var masked = ""
        masked.reserveCapacity(input.count)
        var i = input.startIndex

        while i < input.endIndex {
            if input[i] == "`" {
                var tickCount = 0
                while i < input.endIndex, input[i] == "`" {
                    tickCount += 1
                    i = input.index(after: i)
                }
                let codeText: String
                if let closeStart = findClosingBacktickStart(in: input, from: i, count: tickCount) {
                    codeText = String(input[i..<closeStart])
                    i = input.index(closeStart, offsetBy: tickCount)
                } else {
                    // 流式未闭合的反引号：去掉起始反引号，保留后面已到达的代码字符。
                    codeText = String(input[i...])
                    i = input.endIndex
                }
                let tokenIndex = spans.count
                spans.append(codeText)
                masked.append(marker)
                masked.append(String(tokenIndex))
                masked.append(marker)
            } else {
                masked.append(input[i])
                i = input.index(after: i)
            }
        }

        let stripped = stripEmphasis(masked)
        return restorePlaceholders(stripped, marker: marker, spans: spans)
    }

    private static func restorePlaceholders(
        _ input: String,
        marker: String,
        spans: [String]
    ) -> String {
        guard !spans.isEmpty else { return input }
        let mLen = marker.count
        var out = ""
        out.reserveCapacity(input.count)
        var i = input.startIndex

        while i < input.endIndex {
            if matches(marker, in: input, at: i) {
                let digitsStart = input.index(i, offsetBy: mLen)
                var j = digitsStart
                while j < input.endIndex, input[j].isASCII, input[j].isNumber {
                    j = input.index(after: j)
                }
                if j > digitsStart,
                   matches(marker, in: input, at: j),
                   let idx = Int(input[digitsStart..<j]),
                   idx >= 0, idx < spans.count {
                    out.append(spans[idx])
                    i = input.index(j, offsetBy: mLen)
                    continue
                }
            }
            out.append(input[i])
            i = input.index(after: i)
        }
        return out
    }

    private static func findClosingBackticks(
        in input: String,
        from start: String.Index,
        count: Int
    ) -> String.Index? {
        guard let closeStart = findClosingBacktickStart(in: input, from: start, count: count) else {
            return nil
        }
        return input.index(closeStart, offsetBy: count)
    }

    private static func findClosingBacktickStart(
        in input: String,
        from start: String.Index,
        count: Int
    ) -> String.Index? {
        var i = start
        while i < input.endIndex {
            if input[i] == "`" {
                let runStart = i
                var run = 0
                while i < input.endIndex, input[i] == "`" {
                    run += 1
                    i = input.index(after: i)
                }
                if run == count { return runStart }
            } else {
                i = input.index(after: i)
            }
        }
        return nil
    }

    private static func stripEmphasis(_ input: String) -> String {
        var text = input
        text = stripPaired(text, delimiter: "**", requireWordBoundary: false)
        text = stripPaired(text, delimiter: "~~", requireWordBoundary: false)
        text = stripPaired(text, delimiter: "__", requireWordBoundary: true)
        text = stripPaired(text, delimiter: "*", requireWordBoundary: false)
        text = stripPaired(text, delimiter: "_", requireWordBoundary: true)
        text = stripDanglingDoubleDelimiter(text, delimiter: "**")
        text = stripDanglingDoubleDelimiter(text, delimiter: "~~")
        return text
    }

    private static func stripPaired(
        _ input: String,
        delimiter: String,
        requireWordBoundary: Bool
    ) -> String {
        guard input.contains(delimiter) else { return input }
        let dLen = delimiter.count
        var out = ""
        out.reserveCapacity(input.count)
        var i = input.startIndex

        while i < input.endIndex {
            if matches(delimiter, in: input, at: i) {
                let prevOK = !requireWordBoundary || i == input.startIndex
                    || !isIdentifierChar(input[input.index(before: i)])
                let contentStart = input.index(i, offsetBy: dLen)
                let openOK = contentStart < input.endIndex
                    && !input[contentStart].isWhitespace
                    && !matches(delimiter, in: input, at: contentStart)

                if prevOK, openOK,
                   let closeStart = findClosingDelimiter(
                       delimiter,
                       in: input,
                       from: contentStart,
                       requireWordBoundary: requireWordBoundary
                   ) {
                    out.append(contentsOf: input[contentStart..<closeStart])
                    i = input.index(closeStart, offsetBy: dLen)
                    continue
                }
            }
            out.append(input[i])
            i = input.index(after: i)
        }
        return out
    }

    private static func findClosingDelimiter(
        _ delimiter: String,
        in input: String,
        from contentStart: String.Index,
        requireWordBoundary: Bool
    ) -> String.Index? {
        let dLen = delimiter.count
        var j = contentStart
        while j < input.endIndex {
            if matches(delimiter, in: input, at: j), j > contentStart {
                let prevChar = input[input.index(before: j)]
                let afterClose = input.index(j, offsetBy: dLen)
                let nextOK = !requireWordBoundary || afterClose == input.endIndex
                    || !isIdentifierChar(input[afterClose])
                if !prevChar.isWhitespace, nextOK {
                    return j
                }
            }
            j = input.index(after: j)
        }
        return nil
    }

    /// 清理流式半截未闭合的双字符装饰（如 `**Inspecting` 或 `Inspecting**`），保留 `2 ** 3`。
    private static func stripDanglingDoubleDelimiter(_ input: String, delimiter: String) -> String {
        guard input.contains(delimiter) else { return input }
        let dLen = delimiter.count
        var out = ""
        out.reserveCapacity(input.count)
        var i = input.startIndex

        while i < input.endIndex {
            if matches(delimiter, in: input, at: i) {
                let after = input.index(i, offsetBy: dLen)
                let precededBySpaceOrStart = i == input.startIndex || input[input.index(before: i)].isWhitespace
                let followedByNonSpace = after < input.endIndex && !input[after].isWhitespace
                let precededByNonSpace = i > input.startIndex && !input[input.index(before: i)].isWhitespace
                let followedBySpaceOrEnd = after == input.endIndex || input[after].isWhitespace
                if (precededBySpaceOrStart && followedByNonSpace) || (precededByNonSpace && followedBySpaceOrEnd) {
                    i = after
                    continue
                }
            }
            out.append(input[i])
            i = input.index(after: i)
        }
        return out
    }

    private static func matches(_ needle: String, in haystack: String, at index: String.Index) -> Bool {
        haystack[index...].hasPrefix(needle)
    }

    private static func isIdentifierChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_"
    }

    private static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func truncate(_ text: String, maxLength: Int) -> String {
        guard text.count > maxLength else { return text }
        guard maxLength > 1 else { return String(text.prefix(maxLength)) }
        let cut = String(text.prefix(maxLength - 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        return cut.isEmpty ? "…" : cut + "…"
    }
}
