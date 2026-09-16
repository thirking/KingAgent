import AppKit
import SwiftUI

/// 整条消息渲染进**一个** NSTextView。
///
/// 之前每个 markdown 块各是一个 SwiftUI `Text`，而 `textSelection` 的作用域就是那个 Text，
/// 拖拽选不到相邻块里去——表现就是「一次只能选中一段」。改成一个 NSTextView 之后，
/// 跨段落、跨代码块的选择与 ⌘C 都走 AppKit 原生路径。
struct MarkdownBody: View {
    let source: String
    /// 覆盖正文颜色（错误消息用红色）。nil 走 `NSColor.labelColor`。
    let tint: Color?

    /// 正文阅读宽度：窗口再宽也不让一行拉到近百字。聊天区和子代理面板都按它收窄。
    static let maxContentWidth: CGFloat = 720

    init(source: String, tint: Color? = nil) {
        self.source = source
        self.tint = tint
    }

    var body: some View {
        MarkdownTextView(source: source, tint: tint)
    }
}

private struct MarkdownTextView: NSViewRepresentable {
    let source: String
    let tint: Color?

    func makeNSView(context: Context) -> MarkdownNSTextView {
        let view = MarkdownNSTextView()
        view.render(source: source, tint: tint)
        return view
    }

    func updateNSView(_ nsView: MarkdownNSTextView, context: Context) {
        nsView.render(source: source, tint: tint)
    }

    /// 高度随宽度变（自动换行），所以必须由我们量给 SwiftUI，不能靠 NSTextView 自己的滚动。
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MarkdownNSTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? nsView.fallbackWidth
        guard width.isFinite, width > 0 else { return nil }
        return CGSize(width: width, height: nsView.height(forWidth: width))
    }
}

/// 只读、无内滚动的文本视图：TextKit 1（`NSLayoutManager`），表格要靠它。
final class MarkdownNSTextView: NSTextView {
    private var renderedSource: String?
    private var renderedTint: Color?
    private var contentWidth: CGFloat = 0
    private var measuredWidth: CGFloat = 0
    private var measuredHeight: CGFloat = 0

    var fallbackWidth: CGFloat {
        contentWidth > 0 ? contentWidth : MarkdownBody.maxContentWidth
    }

    init() {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(
            size: NSSize(width: MarkdownBody.maxContentWidth, height: CGFloat.greatestFiniteMagnitude)
        )
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        super.init(frame: .zero, textContainer: container)

        isEditable = false
        isSelectable = true
        isRichText = false
        drawsBackground = false
        allowsUndo = false
        textContainerInset = .zero
        isVerticallyResizable = false
        isHorizontallyResizable = false
        container.widthTracksTextView = false
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    required init?(coder: NSCoder) {
        fatalError("MarkdownNSTextView 只支持代码创建")
    }

    func render(source: String, tint: Color?) {
        guard source != renderedSource || tint != renderedTint else { return }
        renderedSource = source
        renderedTint = tint
        textStorage?.setAttributedString(MarkdownRenderer.build(source: source, tint: tint))
        measuredHeight = 0
        measuredWidth = 0
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    func height(forWidth width: CGFloat) -> CGFloat {
        applyWidth(width)
        if abs(width - measuredWidth) < 0.5, measuredHeight > 0 { return measuredHeight }
        guard let container = textContainer, let layout = layoutManager else { return measuredHeight }
        layout.ensureLayout(for: container)
        measuredWidth = width
        measuredHeight = ceil(layout.usedRect(for: container).height)
        return measuredHeight
    }

    private func applyWidth(_ width: CGFloat) {
        guard width > 0, abs(width - contentWidth) > 0.5 else { return }
        contentWidth = width
        measuredWidth = 0  // 宽度变了，上一轮量出的高度作废，否则会滞后一轮（表现为末段被裁）
        textContainer?.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        invalidateIntrinsicContentSize()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        applyWidth(newSize.width)
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: height(forWidth: fallbackWidth))
    }
}

/// markdown 块 → **一个** NSAttributedString。间距挂在前一块的末段落上，所以块与块之间
/// 恰好一段间隔（表格自己算不了下边距，补一个固定高度的空段落）。
private enum MarkdownRenderer {

    static func build(source: String, tint: Color?) -> NSAttributedString {
        let color = tint.map { NSColor($0) } ?? .labelColor
        let blocks = MarkdownParser.parse(source)
        let out = NSMutableAttributedString()

        for (index, block) in blocks.enumerated() {
            let gap = index < blocks.count - 1 ? MarkdownParser.topSpacing(before: blocks[index + 1]) : 0
            out.append(attributed(for: block, color: color))
            guard gap > 0 else { continue }
            if case .table = block {
                out.append(spacer(gap))
            } else {
                applyTrailingSpacing(out, gap: gap)
            }
        }
        return out
    }

    private static var bodyFont: NSFont { NSFont.preferredFont(forTextStyle: .body) }
    private static var codeFont: NSFont {
        NSFont.monospacedSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .callout).pointSize, weight: .regular)
    }
    private static var labelFont: NSFont {
        NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .caption1).pointSize)
    }

    private static func headingFont(_ level: Int) -> NSFont {
        let style: NSFont.TextStyle
        switch level {
        case 1: style = .title2
        case 2: style = .title3
        case 3: style = .headline
        default: style = .subheadline
        }
        return NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: style).pointSize, weight: .semibold)
    }

    private static func attributed(for block: MarkdownParser.Block, color: NSColor) -> NSAttributedString {
        switch block {
        case .heading(let level, let text):
            return line(inline(text, font: headingFont(level), color: color), style: baseStyle())
        case .paragraph(let text):
            return line(inline(text, font: bodyFont, color: color), style: baseStyle())
        case .bullets(let items):
            return bullets(items, color: color)
        case .code(let lang, let code):
            return codeBlock(lang: lang, code: code, color: color)
        case .table(let header, let alignments, let rows):
            return table(header: header, alignments: alignments, rows: rows, color: color)
        }
    }

    private static func bullets(_ items: [String], color: NSColor) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for (index, item) in items.enumerated() {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 3
            style.headIndent = 16
            style.tabStops = [NSTextTab(textAlignment: .left, location: 16)]
            style.paragraphSpacing = index == items.count - 1 ? 0 : 6
            let paragraph = NSMutableAttributedString()
            paragraph.append(NSAttributedString(string: "•\t", attributes: [
                .font: bodyFont,
                .foregroundColor: color,
            ]))
            paragraph.append(inline(item, font: bodyFont, color: color))
            out.append(line(paragraph, style: style))
        }
        return out
    }

    /// 代码块原来是独立视图（语言标签 + 圆角底 + 横向滚动）。塞进单一样本后横向滚动没了，
    /// 长行改为折行；底色只能刷在字符上，所以不再铺满整宽。
    private static func codeBlock(lang: String, code: String, color: NSColor) -> NSAttributedString {
        let out = NSMutableAttributedString()
        if !lang.isEmpty {
            out.append(line(NSAttributedString(string: lang, attributes: [
                .font: labelFont,
                .foregroundColor: NSColor.secondaryLabelColor,
            ]), style: baseStyle()))
        }

        let background = NSColor.labelColor.withAlphaComponent(0.06)
        for raw in code.components(separatedBy: "\n") {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 0
            style.firstLineHeadIndent = 10
            style.headIndent = 10
            out.append(line(NSAttributedString(string: raw.isEmpty ? " " : raw, attributes: [
                .font: codeFont,
                .foregroundColor: color,
                .backgroundColor: background,
            ]), style: style))
        }
        return out
    }

    private static func table(
        header: [String],
        alignments: [MarkdownParser.ColumnAlignment],
        rows: [[String]],
        color: NSColor
    ) -> NSAttributedString {
        let table = NSTextTable()
        table.numberOfColumns = max(header.count, 1)
        table.layoutAlgorithm = .automaticLayoutAlgorithm
        table.collapsesBorders = true
        table.hidesEmptyCells = false

        let background = NSColor.labelColor.withAlphaComponent(0.05)
        let out = NSMutableAttributedString()

        func appendRow(_ cells: [String], row: Int, isHeader: Bool) {
            for (column, cell) in cells.enumerated() {
                let block = NSTextTableBlock(
                    table: table,
                    startingRow: row,
                    rowSpan: 1,
                    startingColumn: column,
                    columnSpan: 1
                )
                block.backgroundColor = background
                block.setBorderColor(.separatorColor)
                // 只画横线（表头下沿 + 行间），跟原来的 Grid + Divider 一致，不画竖线。
                block.setWidth(0.5, type: .absoluteValueType, for: .border, edge: .minY)
                block.setWidth(0.5, type: .absoluteValueType, for: .border, edge: .maxY)
                block.setWidth(0, type: .absoluteValueType, for: .border, edge: .minX)
                block.setWidth(0, type: .absoluteValueType, for: .border, edge: .maxX)
                block.setWidth(8, type: .absoluteValueType, for: .padding, edge: .minX)
                block.setWidth(8, type: .absoluteValueType, for: .padding, edge: .maxX)
                block.setWidth(3, type: .absoluteValueType, for: .padding, edge: .minY)
                block.setWidth(3, type: .absoluteValueType, for: .padding, edge: .maxY)

                let style = NSMutableParagraphStyle()
                style.textBlocks = [block]
                style.alignment = textAlignment(alignments, column: column)
                style.lineSpacing = 3

                let font = isHeader ? variant(of: bodyFont, bold: true, italic: false) : bodyFont
                out.append(line(inline(cell.isEmpty ? " " : cell, font: font, color: color), style: style))
            }
        }

        appendRow(header, row: 0, isHeader: true)
        for (index, row) in rows.enumerated() {
            appendRow(row, row: index + 1, isHeader: false)
        }
        return out
    }

    private static func textAlignment(_ alignments: [MarkdownParser.ColumnAlignment], column: Int) -> NSTextAlignment {
        guard column < alignments.count else { return .left }
        switch alignments[column] {
        case .leading: return .left
        case .center: return .center
        case .trailing: return .right
        }
    }

    private static func inline(_ markdown: String, font: NSFont, color: NSColor) -> NSAttributedString {
        guard let parsed = try? AttributedString(
            markdown: markdown,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else {
            return NSAttributedString(string: markdown, attributes: [.font: font, .foregroundColor: color])
        }

        let out = NSMutableAttributedString()
        for run in parsed.runs {
            let intent = run.inlinePresentationIntent ?? []
            let bold = intent.contains(.stronglyEmphasized)
            let italic = intent.contains(.emphasized)

            var attributes: [NSAttributedString.Key: Any] = [
                .font: intent.contains(.code)
                    ? NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: bold ? .semibold : .regular)
                    : variant(of: font, bold: bold, italic: italic),
                .foregroundColor: color,
            ]
            if intent.contains(.strikethrough) {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let link = run.link {
                attributes[.link] = link
                attributes[.foregroundColor] = NSColor.linkColor
            }
            out.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
        }
        return out
    }

    private static func variant(of font: NSFont, bold: Bool, italic: Bool) -> NSFont {
        guard bold || italic else { return font }
        var traits: NSFontDescriptor.SymbolicTraits = []
        if bold { traits.insert(.bold) }
        if italic { traits.insert(.italic) }
        return NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(traits), size: font.pointSize) ?? font
    }

    private static func baseStyle(spacing: CGFloat = 0) -> NSMutableParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        style.paragraphSpacing = spacing
        return style
    }

    /// 一个段落：正文 + 换行符，并把段落样式铺满整段（只挂在换行符上不生效）。
    private static func line(_ body: NSAttributedString, style: NSParagraphStyle) -> NSAttributedString {
        let out = NSMutableAttributedString(attributedString: body)
        let terminator = NSMutableAttributedString(string: "\n")
        terminator.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: terminator.length))
        out.append(terminator)
        out.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: out.length))
        return out
    }

    /// 固定高度的空行，用来在表格后面补出块间距。
    private static func spacer(_ height: CGFloat) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = height
        style.maximumLineHeight = height
        return NSAttributedString(string: "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 1),
            .paragraphStyle: style,
        ])
    }

    /// 把块间距挂到前一块的最后一个段落上，这样间隔只出现在块与块之间。
    private static func applyTrailingSpacing(_ out: NSMutableAttributedString, gap: CGFloat) {
        let text = out.string as NSString
        var end = text.length
        guard end > 0 else { return }
        if text.character(at: end - 1) == 0x0A { end -= 1 }
        let previousBreak = text.range(
            of: "\n",
            options: .backwards,
            range: NSRange(location: 0, length: end)
        )
        let start = previousBreak.location == NSNotFound ? 0 : previousBreak.location + 1
        guard end > start else { return }

        out.enumerateAttribute(
            .paragraphStyle,
            in: NSRange(location: start, length: end - start),
            options: []
        ) { value, range, _ in
            let style = NSMutableParagraphStyle()
            if let existing = value as? NSParagraphStyle { style.setParagraphStyle(existing) }
            style.paragraphSpacing = gap
            out.addAttribute(.paragraphStyle, value: style, range: range)
        }
    }
}

/// Block-level markdown-ish parser: headings, code fences, lists, tables, inline styling.
private enum MarkdownParser {

    enum Block: Hashable {
        case heading(level: Int, text: String)
        case code(lang: String, code: String)
        case paragraph(String)
        case bullets([String])
        case table(header: [String], alignments: [ColumnAlignment], rows: [[String]])
    }

    enum ColumnAlignment: Hashable {
        case leading, center, trailing
    }

    /// 标题上方的留白大于下方，层级靠留白就能看出来；其余块之间留一段呼吸。
    static func topSpacing(before block: Block) -> CGFloat {
        switch block {
        case .heading: return 20
        default: return 12
        }
    }

    /// ``` 或 ~~~ 围栏，长度可变，闭合围栏不短于开启围栏。
    private struct Fence {
        let marker: Character
        let length: Int
        let lang: String

        static func opening(_ line: String) -> Fence? {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let marker = trimmed.first, marker == "`" || marker == "~" else { return nil }
            let length = trimmed.prefix { $0 == marker }.count
            guard length >= 3 else { return nil }
            let info = trimmed.dropFirst(length).trimmingCharacters(in: .whitespaces)
            return Fence(marker: marker, length: length, lang: info.split(separator: " ").first.map(String.init) ?? "")
        }

        func isClosing(_ line: String) -> Bool {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let run = trimmed.prefix { $0 == marker }.count
            return run >= length && trimmed.dropFirst(run).trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    private static func parseTable(_ lines: [String]) -> Block? {
        guard lines.count >= 2 else { return nil }
        let header = splitRow(lines[0])
        let delimiters = splitRow(lines[1])
        guard !header.isEmpty,
              delimiters.count == header.count,
              delimiters.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0 == "-" || $0 == ":" } })
        else { return nil }
        let rows = lines.dropFirst(2).map { line -> [String] in
            var cells = splitRow(line)
            while cells.count < header.count { cells.append("") }
            return cells.count > header.count ? Array(cells.prefix(header.count)) : cells
        }
        return .table(header: header, alignments: delimiters.map(alignment(for:)), rows: rows)
    }

    /// `:--` 左对齐、`:-:` 居中、`--:` 右对齐，无冒号按左对齐。
    private static func alignment(for delimiter: String) -> ColumnAlignment {
        let leading = delimiter.hasPrefix(":")
        let trailing = delimiter.hasSuffix(":")
        if leading && trailing { return .center }
        return trailing ? .trailing : .leading
    }

    /// 按未转义的 `|` 拆分表格行，并去掉首尾由管道符产生的空单元格。
    private static func splitRow(_ line: String) -> [String] {
        var cells: [String] = []
        var cell = ""
        var escaped = false
        for ch in line.trimmingCharacters(in: .whitespaces) {
            if escaped {
                if ch != "|" { cell.append("\\") }
                cell.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" {
                escaped = true
                continue
            }
            if ch == "|" {
                cells.append(cell.trimmingCharacters(in: .whitespaces))
                cell = ""
                continue
            }
            cell.append(ch)
        }
        if escaped { cell.append("\\") }
        cells.append(cell.trimmingCharacters(in: .whitespaces))
        if cells.first?.isEmpty == true { cells.removeFirst() }
        if cells.last?.isEmpty == true { cells.removeLast() }
        return cells
    }

    static func parse(_ source: String) -> [Block] {
        var blocks: [Block] = []
        var paragraph: [String] = []
        var bullets: [String] = []
        var fence: Fence?
        var codeLines: [String] = []

        func flushParagraph() {
            let t = paragraph.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { blocks.append(.paragraph(t)) }
            paragraph.removeAll()
        }
        func flushBullets() {
            if !bullets.isEmpty {
                blocks.append(.bullets(bullets))
                bullets.removeAll()
            }
        }
        func flushAll() {
            flushParagraph()
            flushBullets()
        }

        var pendingTable: [String] = []

        func flushTable() {
            guard let table = parseTable(pendingTable) else {
                paragraph.append(contentsOf: pendingTable)
                pendingTable.removeAll()
                return
            }
            flushAll()
            blocks.append(table)
            pendingTable.removeAll()
        }

        for rawLine in source.components(separatedBy: "\n") {
            let line = rawLine
            if let open = fence {
                if open.isClosing(line) {
                    blocks.append(.code(lang: open.lang, code: codeLines.joined(separator: "\n")))
                    codeLines = []
                    fence = nil
                } else {
                    codeLines.append(line)
                }
                continue
            }
            if let open = Fence.opening(line) {
                flushTable()
                flushAll()
                fence = open
                continue
            }

            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flushTable()
                flushAll()
                continue
            }
            if !pendingTable.isEmpty, trimmed.contains("|") {
                pendingTable.append(line)
                continue
            }
            flushTable()
            if trimmed.hasPrefix("### ") {
                flushAll()
                blocks.append(.heading(level: 3, text: String(trimmed.dropFirst(4))))
                continue
            }
            if trimmed.hasPrefix("## ") {
                flushAll()
                blocks.append(.heading(level: 2, text: String(trimmed.dropFirst(3))))
                continue
            }
            if trimmed.hasPrefix("# ") {
                flushAll()
                blocks.append(.heading(level: 1, text: String(trimmed.dropFirst(2))))
                continue
            }
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                flushParagraph()
                bullets.append(String(trimmed.dropFirst(2)))
                continue
            }
            if trimmed.hasPrefix("1. ") || trimmed.range(of: #"^\d+\. "#, options: .regularExpression) != nil {
                flushParagraph()
                if let dot = trimmed.firstIndex(of: ".") {
                    bullets.append(String(trimmed[trimmed.index(after: dot)...]).trimmingCharacters(in: .whitespaces))
                }
                continue
            }
            flushBullets()
            if trimmed.contains("|") {
                flushAll()
                pendingTable = [line]
                continue
            }
            paragraph.append(line)
        }
        if let open = fence {
            blocks.append(.code(lang: open.lang, code: codeLines.joined(separator: "\n")))
        }
        flushTable()
        flushAll()
        if blocks.isEmpty && !source.isEmpty {
            blocks.append(.paragraph(source))
        }
        return blocks
    }
}
