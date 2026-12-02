import AppKit
import SwiftUI

/// 一条消息分成若干片段渲染：正文片段进**一个** NSTextView（跨段落选择靠它），代码块是独立视图/// （单个文本视图里没法让代码块横向滚动）。
///
/// 早先每个 markdown 块各是一个 SwiftUI `Text`，而 `textSelection` 的作用域就是那个 Text，
/// 拖拽选不到相邻块里去——表现就是「一次只能选中一段」。正文合成一个 NSTextView 之后，
/// 段落之间、段落与表格之间的选择与 ⌘C 都走 AppKit 原生路径。
struct MarkdownBody: View {
    let source: String
    /// 覆盖正文颜色（错误消息用红色）。nil 走 `NSColor.labelColor`。
    let tint: Color?

    /// 正文阅读宽度：窗口再宽也不让一行拉到近百字。聊天区和子代理面板都按它收窄。
    /// 改这里要一并看 `DetailLayout.contentColumnWidth`——并排/收起阈值按同一个值算。
    static let maxContentWidth: CGFloat = 720

    private let segments: [Segment]

    init(source: String, tint: Color? = nil) {
        self.source = source
        self.tint = tint
        self.segments = Self.segments(from: MarkdownParser.parse(source))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                switch segment {
                case .prose(let blocks, let trailingGap):
                    MarkdownTextView(blocks: blocks, trailingGap: trailingGap, tint: tint)
                        .fixedSize(horizontal: false, vertical: true)
                case .code(let lang, let code, let bottomGap):
                    MarkdownCodeBlock(lang: lang, code: code)
                        .padding(.bottom, bottomGap)
                }
            }
        }
    }

    /// 连续的非代码块合成一个正文片段，代码块各自成段。块间距一律由**前面**那块承担：
    /// 正文片段挂在末段落的段落间距上，代码块挂在自己的下边距上，每个边界只出现一次。
    /// 同文件里的渲染探针要复用这段切分，所以不是类型私有。
    fileprivate static func segments(from blocks: [MarkdownParser.Block]) -> [Segment] {
        func gap(after index: Int) -> CGFloat {
            index + 1 < blocks.count ? MarkdownParser.topSpacing(before: blocks[index + 1]) : 0
        }

        var out: [Segment] = []
        var prose: [MarkdownParser.Block] = []

        func flushProse(endingAt index: Int) {
            guard !prose.isEmpty else { return }
            out.append(.prose(blocks: prose, trailingGap: gap(after: index)))
            prose.removeAll()
        }

        for (index, block) in blocks.enumerated() {
            if case .code(let lang, let code) = block {
                flushProse(endingAt: index - 1)
                out.append(.code(lang: lang, code: code, bottomGap: gap(after: index)))
            } else {
                prose.append(block)
            }
        }
        flushProse(endingAt: blocks.count - 1)
        return out
    }
}

private enum Segment {
    case prose(blocks: [MarkdownParser.Block], trailingGap: CGFloat)
    case code(lang: String, code: String, bottomGap: CGFloat)
}

/// 代码块：独立视图 + 横向滚动，长行不折行（单个 NSTextView 做不到）。代价是它把正文切成两段，
/// 跨代码块的选择不再连续——这是「横向滚动」与「整条跨块选择」的取舍，不是可以两边都占的。
private struct MarkdownCodeBlock: View {
    let lang: String
    let code: String

    @State private var copied = false
    /// 视口外先用等宽纯文本占位。高亮要扫整段代码，滚进屏幕再做，离开后不拆掉，免得选区被清掉。
    @State private var highlighted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ScrollView(.horizontal, showsIndicators: false) {
                codeBody
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
                    .fixedSize()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.06)))
        // 修饰符在横向滚动外面，看的才是聊天区那条纵向滚动，而不是代码块自己的横滚。
        .onScrollVisibilityChange(threshold: 0.01) { visible in
            if visible { highlighted = true }
        }
    }

    @ViewBuilder
    private var codeBody: some View {
        if highlighted {
            Text(SyntaxHighlight.attributed(code, language: lang))
        } else {
            Text(verbatim: code)
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "chevron.left.forwardslash.chevron.right")
                .font(.system(size: 11, weight: .medium))
            Text(lang.isEmpty ? "代码" : lang)
                .font(.system(size: 13, weight: .semibold))
            Spacer(minLength: 12)
            Button(action: copy) {
                Image(systemName: copied ? "checkmark" : "square.on.square")
                    .font(.system(size: 12))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(copied ? Color.green : Color.secondary)
            .help("复制代码")
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 4)
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}

private struct MarkdownTextView: NSViewRepresentable {
    let blocks: [MarkdownParser.Block]
    let trailingGap: CGFloat
    let tint: Color?

    func makeNSView(context: Context) -> MarkdownNSTextView {
        let view = MarkdownNSTextView()
        view.render(blocks: blocks, trailingGap: trailingGap, tint: tint)
        return view
    }

    func updateNSView(_ nsView: MarkdownNSTextView, context: Context) {
        nsView.render(blocks: blocks, trailingGap: trailingGap, tint: tint)
    }

    /// 高度随宽度变（自动换行），所以必须由我们量给 SwiftUI，不能靠 NSTextView 自己的滚动。
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MarkdownNSTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? nsView.fallbackWidth
        guard width.isFinite, width > 0 else { return nil }
        return CGSize(width: width, height: nsView.height(forWidth: width))
    }
}

/// 行内代码底色块：底色是画上去的、不占排版空间，所以相邻文字必须自己让开，
/// 否则块的边缘会压到旁边的字上（看着就是「紧贴／重叠」）。
private enum MarkdownInlineCode {
    /// 底色块在代码墨迹左右各外扩多少
    static let padding: CGFloat = 3.5
    /// 底色块纵向取代码字体自身的行盒，再整体下移这一点：字体的上缘留了音标空档
    /// （ascender ≈ 0.97em，而代码里最高的墨迹只到 ≈ 0.8em），照搬行盒会偏上。
    static let verticalShift: CGFloat = 0.5
    /// 底色块外缘与相邻文字之间要留出的空隙
    static let gap: CGFloat = 3
    /// 相邻文字要挪开的距离：底色块已经外扩了 padding，所以是两者之和
    static var inset: CGFloat { padding + gap }
}

/// 段内行距：正文、列表、表格共用。按 CSS `line-height: 1.5` 折算，基准取中文回退字体的行高，
/// 所以含中文的行才是正好 1.5 倍——纯拉丁行会略低于 1.5，这是取舍不是笔误。
private enum MarkdownLineSpacing {
    static let body: CGFloat = 3.5

    /// 行距拆成两半：一半用 `minimumLineHeight` 顶到字面上方，一半用 `lineSpacing` 留在下方。
    /// AppKit 默认把 `lineSpacing` 整块加在行片段底部，字面就贴顶——而选中蓝底画的就是行片段，
    /// 于是「字没在蓝底里居中」，正文块下面的留白也比上面厚。拆开之后字面落在行中间，两处一起正。
    /// 行高总和不变（仍是默认行高 + body），行与行的节奏不受影响。
    static func apply(to style: NSMutableParagraphStyle, font: NSFont) {
        // 默认行高 = 上下缘 + 字体自身的 leading（NSFont 的 ascender/descender/leading 就够，
        // 不必为此养一个 NSLayoutManager）。
        let natural = font.ascender - font.descender + font.leading
        style.minimumLineHeight = natural + body / 2
        style.lineSpacing = body / 2
    }
}

/// 行内代码的圆角底色：`NSAttributedString.backgroundColor` 画出来是直角矩形，圆角只能自己画。
private final class MarkdownLayoutManager: NSLayoutManager {
    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)

        guard let storage = textStorage, let container = textContainers.first else { return }
        let characters = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)

        storage.enumerateAttribute(
            MarkdownAttributes.inlineCodeBackground,
            in: characters,
            options: []
        ) { value, range, _ in
            guard let color = value as? NSColor else { return }
            let glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let font = (storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont)
                ?? NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            // 尾字上的 kern 是给相邻文字让位用的，会算进包围矩形；画的时候要扣回来，
            // 否则色块右侧会把刚让出来的空隙又吃掉。它只作用在**最后一行**上。
            let trailingKern = (storage.attribute(.kern, at: range.location + range.length - 1, effectiveRange: nil) as? CGFloat) ?? 0

            // 纵向不能照抄包围矩形：它是**行片段**的高度，段落行距被算在片段底部，色块在每行都会
            // 整体下坠一截（行距越大越明显）。改成按行取基线，用代码字体自身的上下缘撑出色块。
            var chips: [NSRect] = []
            enumerateLineFragments(forGlyphRange: glyphs) { _, _, _, lineGlyphs, _ in
                let onThisLine = NSIntersectionRange(lineGlyphs, glyphs)
                guard onThisLine.length > 0 else { return }
                self.enumerateEnclosingRects(
                    forGlyphRange: onThisLine,
                    withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                    in: container
                ) { rect, _ in
                    let baseline = rect.minY + self.location(forGlyphAt: onThisLine.location).y
                    chips.append(NSRect(
                        x: rect.minX,
                        y: baseline - font.ascender + MarkdownInlineCode.verticalShift,
                        width: rect.width,
                        height: font.ascender - font.descender
                    ))
                }
            }

            for (index, chip) in chips.enumerated() {
                // 横向留出 padding 当内边距。
                var box = chip.insetBy(dx: -MarkdownInlineCode.padding, dy: 0)
                if index == chips.count - 1 { box.size.width -= trailingKern }
                // 跨行时包围矩形会给到行片段边缘，别让色块越过正文列（否则左右各出血一点）。
                box.origin.x = max(box.origin.x, 0)
                box.size.width = min(box.maxX, container.size.width) - box.origin.x
                guard box.width > 0 else { continue }
                box = box.offsetBy(dx: origin.x, dy: origin.y)
                color.setFill()
                NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
            }
        }
    }
}

/// 行内代码底色走自定义属性：`.backgroundColor` 只能刷直角矩形，圆角块交给
/// `MarkdownLayoutManager.drawBackground` 画。
private enum MarkdownAttributes {
    static var inlineCodeBackground: NSAttributedString.Key {
        NSAttributedString.Key("com.kingagent.markdown.inlineCodeBackground")
    }
}

/// 只读、无内滚动的文本视图：TextKit 1（`NSLayoutManager`），表格要靠它。
private final class MarkdownNSTextView: NSTextView {
    private var renderedBlocks: [MarkdownParser.Block]?
    private var renderedGap: CGFloat = 0
    private var renderedTint: Color?
    private var contentWidth: CGFloat = 0
    private var measuredWidth: CGFloat = 0
    private var measuredHeight: CGFloat = 0

    var fallbackWidth: CGFloat {
        contentWidth > 0 ? contentWidth : MarkdownBody.maxContentWidth
    }

    init() {
        let storage = NSTextStorage()
        let layout = MarkdownLayoutManager()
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

    func render(blocks: [MarkdownParser.Block], trailingGap: CGFloat, tint: Color?) {
        guard blocks != renderedBlocks || trailingGap != renderedGap || tint != renderedTint else { return }
        renderedBlocks = blocks
        renderedGap = trailingGap
        renderedTint = tint
        textStorage?.setAttributedString(
            MarkdownRenderer.build(blocks: blocks, trailingGap: trailingGap, tint: tint)
        )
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
        // 每段都以换行符结尾，TextKit 会在正文后面多排一个空行片段（约一行高），usedRect 把它
        // 算进来，正文块下面就比上面多出一行的留白。扣掉它。
        var used = layout.usedRect(for: container).height
        if string.hasSuffix("\n") { used -= layout.extraLineFragmentRect.height }
        measuredHeight = ceil(max(used, 0))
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

/// 正文片段 → **一个** NSAttributedString。间距挂在前一块的末段落上，所以块与块之间恰好一段
/// 间隔（表格自己算不了下边距，补一个固定高度的空段落）。
private enum MarkdownRenderer {

    static func build(blocks: [MarkdownParser.Block], trailingGap: CGFloat, tint: Color?) -> NSAttributedString {
        let color = tint.map { NSColor($0) } ?? .labelColor
        let out = NSMutableAttributedString()

        for (index, block) in blocks.enumerated() {
            let gap = index + 1 < blocks.count
                ? MarkdownParser.topSpacing(before: blocks[index + 1])
                : trailingGap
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
            let font = headingFont(level)
            return line(inline(text, font: font, color: color), style: baseStyle(font: font))
        case .paragraph(let text):
            return line(inline(text, font: bodyFont, color: color), style: baseStyle(font: bodyFont))
        case .bullets(let items):
            return bullets(items, color: color)
        case .code(_, let code):
            // 代码块由 MarkdownCodeBlock 渲染（要横向滚动），这里只是 Block 穷尽所需的兜底。
            return codeLines(code, color: color)
        case .table(let header, let alignments, let rows):
            return table(header: header, alignments: alignments, rows: rows, color: color)
        case .rule:
            return ruleLine(color: color)
        }
    }

    /// 分隔线：一行带上下留白的横线，靠一个 tab 撑满正文字宽，用删除线画出来。
    ///
    /// 制表位要显式给：默认制表位间隔是 0，`tabStops` 留空时 tab 只占一个字符宽（也就画成
    /// 一个点）。把默认间隔设成 28pt 并铺满整行，tab 才会一直跑到正文右边缘。
    private static func ruleLine(color: NSColor) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        MarkdownLineSpacing.apply(to: style, font: bodyFont)
        style.paragraphSpacing = 12
        style.defaultTabInterval = 28
        style.tabStops = (1...40).map {
            NSTextTab(textAlignment: .left, location: CGFloat($0) * 28)
        }
        return NSAttributedString(string: "\t\n", attributes: [
            .font: bodyFont,
            .foregroundColor: color,
            .strikethroughStyle: NSUnderlineStyle.single.rawValue,
            .strikethroughColor: NSColor.separatorColor,
            .paragraphStyle: style,
        ])
    }

    private static func bullets(_ items: [String], color: NSColor) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for (index, item) in items.enumerated() {
            let style = NSMutableParagraphStyle()
            MarkdownLineSpacing.apply(to: style, font: bodyFont)
            style.headIndent = 16
            style.tabStops = [NSTextTab(textAlignment: .left, location: 16)]
            style.paragraphSpacing = index == items.count - 1 ? 0 : 6
            // 逐段的样式要盖到段末换行符上。跟着 `line()` 走的话，多段块的末段换行符会顶着
            // 调用方给整块设的块间距（多余空行），而第一段那个换行符反而把行距丢了。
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

    private static func codeLines(_ code: String, color: NSColor) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 0
        let out = NSMutableAttributedString()
        for raw in code.components(separatedBy: "\n") {
            out.append(line(NSAttributedString(string: raw.isEmpty ? " " : raw, attributes: [
                .font: codeFont,
                .foregroundColor: color,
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

        let out = NSMutableAttributedString()

        func appendRow(_ cells: [String], row: Int, isHeader: Bool) {
            let isLastRow = row == (rows.isEmpty ? 0 : rows.count)
            for (column, cell) in cells.enumerated() {
                let block = NSTextTableBlock(
                    table: table,
                    startingRow: row,
                    rowSpan: 1,
                    startingColumn: column,
                    columnSpan: 1
                )
                block.setBorderColor(.separatorColor)
                // 照参考图：不要单元格底色，外框不画，只在行与行之间画一条细线。
                block.setWidth(0, type: .absoluteValueType, for: .border, edge: .minY)
                block.setWidth(isLastRow ? 0 : 0.5, type: .absoluteValueType, for: .border, edge: .maxY)
                block.setWidth(0, type: .absoluteValueType, for: .border, edge: .minX)
                block.setWidth(0, type: .absoluteValueType, for: .border, edge: .maxX)
                // 首列／末列不留内边距，表格文字才和正文左边缘对齐，横线也正好铺满正文列。
                block.setWidth(column == 0 ? 0 : 12, type: .absoluteValueType, for: .padding, edge: .minX)
                block.setWidth(column == cells.count - 1 ? 0 : 12, type: .absoluteValueType, for: .padding, edge: .maxX)
                block.setWidth(8, type: .absoluteValueType, for: .padding, edge: .minY)
                block.setWidth(8, type: .absoluteValueType, for: .padding, edge: .maxY)

                let font = isHeader ? variant(of: bodyFont, bold: true, italic: false) : bodyFont

                let style = NSMutableParagraphStyle()
                style.textBlocks = [block]
                style.alignment = textAlignment(alignments, column: column)
                MarkdownLineSpacing.apply(to: style, font: font)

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
            let isCode = intent.contains(.code)

            var attributes: [NSAttributedString.Key: Any] = [
                .font: isCode
                    ? NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: bold ? .semibold : .regular)
                    : variant(of: font, bold: bold, italic: italic),
                .foregroundColor: color,
            ]
            if isCode {
                attributes[MarkdownAttributes.inlineCodeBackground] = NSColor.labelColor.withAlphaComponent(0.08)
            }
            if intent.contains(.strikethrough) {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let link = run.link {
                attributes[.link] = link
                attributes[.foregroundColor] = NSColor.linkColor
            }
            out.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
        }
        applyInlineCodeSpacing(to: out)
        return out
    }

    /// 底色块的两侧给相邻文字加上真实间距。用 kern 而不是插空格：kern 是属性，
    /// 复制出来的文本里不会多出可疑空白。
    private static func applyInlineCodeSpacing(to out: NSMutableAttributedString) {
        let text = out.string as NSString
        guard text.length > 0 else { return }

        var adjustments: [(index: Int, amount: CGFloat)] = []
        out.enumerateAttribute(
            MarkdownAttributes.inlineCodeBackground,
            in: NSRange(location: 0, length: out.length),
            options: []
        ) { value, range, _ in
            guard value != nil else { return }
            if range.location > 0 {
                let previous = text.character(at: range.location - 1)
                adjustments.append((range.location - 1, spacing(besideWhitespace: isWhitespace(previous))))
            }
            let last = range.location + range.length - 1
            if last + 1 < text.length {
                let next = text.character(at: last + 1)
                adjustments.append((last, spacing(besideWhitespace: isWhitespace(next))))
            }
        }

        for adjustment in adjustments {
            let existing = (out.attribute(.kern, at: adjustment.index, effectiveRange: nil) as? CGFloat) ?? 0
            out.addAttribute(
                .kern,
                value: existing + adjustment.amount,
                range: NSRange(location: adjustment.index, length: 1)
            )
        }
    }

    /// 相邻已经是空格时，那个空格自己让开了一点，只需补足到期望空隙；相邻是文字时，
    /// 底色块占掉的内边距也要一并让出来，否则字会压到块上。
    private static func spacing(besideWhitespace: Bool) -> CGFloat {
        besideWhitespace ? MarkdownInlineCode.gap : MarkdownInlineCode.inset
    }

    private static func isWhitespace(_ character: unichar) -> Bool {
        guard let scalar = UnicodeScalar(Int(character)) else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    private static func variant(of font: NSFont, bold: Bool, italic: Bool) -> NSFont {
        guard bold || italic else { return font }
        var traits: NSFontDescriptor.SymbolicTraits = []
        if bold { traits.insert(.bold) }
        if italic { traits.insert(.italic) }
        return NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(traits), size: font.pointSize) ?? font
    }

    private static func baseStyle(font: NSFont, spacing: CGFloat = 0) -> NSMutableParagraphStyle {
        let style = NSMutableParagraphStyle()
        MarkdownLineSpacing.apply(to: style, font: font)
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
        /// `---` 分隔线：块级元素，不并进相邻段落。
        case rule
    }

    enum ColumnAlignment: Hashable {
        case leading, center, trailing
    }

    /// 标题上方的留白大于下方，层级靠留白就能看出来；其余块之间留一段呼吸。
    static func topSpacing(before block: Block) -> CGFloat {
        switch block {
        case .heading: return 20
        // 分隔线上方没东西可分隔，留白交给前一块的下边距，否则会叠出一道空行。
        case .rule: return 0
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
        /// Last line seen, blanks included. A blank line only ends a list or a paragraph when
        /// the next non-blank line says so — models routinely space list items out.
        var previousWasBlank = false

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
            // A blank line inside a table is just spacing, so the table stays open until a line
            // that cannot belong to it arrives. Once flushed, the rows are kept and put back
            // verbatim when the header turned out not to be a header — otherwise a stray table
            // silently drops its rows from the transcript.
            let wasPending = !pendingTable.isEmpty
            let collected = pendingTable
            pendingTable.removeAll()
            guard wasPending else { return }
            guard let table = parseTable(collected) else {
                paragraph.append(contentsOf: collected)
                return
            }
            flushAll()
            blocks.append(table)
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
                // A blank line is spacing. It ends a table (handled above), and a list or a
                // paragraph only if the next non-blank line is not a continuation of it.
                previousWasBlank = true
                continue
            }
            if !pendingTable.isEmpty, trimmed.contains("|") {
                pendingTable.append(line)
                previousWasBlank = false
                continue
            }
            flushTable()
            // A horizontal rule is a block between the surrounding text, never glued to it.
            if trimmed.count >= 3, trimmed.allSatisfy({ $0 == "-" || $0 == "*" || $0 == "_" }) {
                flushAll()
                blocks.append(.rule)
                previousWasBlank = false
                continue
            }
            if trimmed.hasPrefix("### ") {
                flushAll()
                blocks.append(.heading(level: 3, text: String(trimmed.dropFirst(4))))
                previousWasBlank = false
                continue
            }
            if trimmed.hasPrefix("## ") {
                flushAll()
                blocks.append(.heading(level: 2, text: String(trimmed.dropFirst(3))))
                previousWasBlank = false
                continue
            }
            if trimmed.hasPrefix("# ") {
                flushAll()
                blocks.append(.heading(level: 1, text: String(trimmed.dropFirst(2))))
                previousWasBlank = false
                continue
            }
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                // A list carries on across blank lines — models space their bullets out.
                if bullets.isEmpty { flushParagraph() }
                bullets.append(String(trimmed.dropFirst(2)))
                previousWasBlank = false
                continue
            }
            if trimmed.hasPrefix("1. ") || trimmed.range(of: #"^\d+\. "#, options: .regularExpression) != nil {
                if bullets.isEmpty { flushParagraph() }
                if let dot = trimmed.firstIndex(of: ".") {
                    bullets.append(String(trimmed[trimmed.index(after: dot)...]).trimmingCharacters(in: .whitespaces))
                }
                previousWasBlank = false
                continue
            }
            // Prose. A blank line before it starts a new paragraph; without one it continues
            // the line above (soft wrap).
            if previousWasBlank || !bullets.isEmpty { flushAll() }
            previousWasBlank = false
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

/// 给 `scripts/verify_transcript_bench.py` 用：同一批合成消息，分别量「全部建成文本视图」和「只建窗口内的」。
/// 文本视图只能在主线程上创建和排版。
@MainActor
enum TranscriptRenderProbe {
    struct Report: Sendable {
        var messages: Int
        var eagerMilliseconds: Double
        var eagerProseViews: Int
        var eagerCodeHighlights: Int
        var windowedMilliseconds: Double
        var windowedProseViews: Int
        var windowedCodeHighlights: Int
        var materializedMessages: Int
        var highlightedMessages: Int

        var text: String {
            let speedup = windowedMilliseconds > 0 ? eagerMilliseconds / windowedMilliseconds : 0
            return """
            transcript_bench messages=\(messages)
            eager_ms=\(String(format: "%.2f", eagerMilliseconds)) prose_views=\(eagerProseViews) code_highlights=\(eagerCodeHighlights)
            windowed_ms=\(String(format: "%.2f", windowedMilliseconds)) prose_views=\(windowedProseViews) code_highlights=\(windowedCodeHighlights) materialized=\(materializedMessages) highlighted=\(highlightedMessages)
            speedup=\(String(format: "%.2f", speedup))x
            """
        }
    }

    /// 奇数条是带围栏的助手回复，偶数条是用户短句。窗口取末尾 `materialized` 条，其中最后 `highlighted` 条才做高亮。
    static func measure(messageCount: Int, materialized: Int, highlighted: Int) -> Report {
        let sources = (0..<messageCount).map(sampleSource)
        _ = layout(sources: Array(sources.prefix(2)), highlight: true)
        let eager = timed { layout(sources: sources, highlight: true) }
        let window = Array(sources.suffix(materialized))
        let richCount = min(highlighted, window.count)
        let plain = Array(window.dropLast(richCount))
        let rich = Array(window.suffix(richCount))
        let windowed = timed {
            var cost = layout(sources: plain, highlight: false)
            cost.add(layout(sources: rich, highlight: true))
            return cost
        }
        return Report(
            messages: messageCount,
            eagerMilliseconds: eager.milliseconds,
            eagerProseViews: eager.cost.prose,
            eagerCodeHighlights: eager.cost.code,
            windowedMilliseconds: windowed.milliseconds,
            windowedProseViews: windowed.cost.prose,
            windowedCodeHighlights: windowed.cost.code,
            materializedMessages: materialized,
            highlightedMessages: richCount
        )
    }

    private struct Cost {
        var prose = 0
        var code = 0

        mutating func add(_ other: Cost) {
            prose += other.prose
            code += other.code
        }
    }

    private static func sampleSource(_ index: Int) -> String {
        if index.isMultiple(of: 2) {
            return "用户问题 \(index)：请看下面的实现，并说明它为什么在长对话里变慢。滚动、选择和流式输出都要保持可用。"
        }
        var lines = ["助手回复 \(index)。先给结论，再给一段会单独建成代码块的示例。", ""]
        lines.append("```swift")
        for line in 0..<24 {
            lines.append("func step\(line)(_ value: Int) -> Int { value &+ \(line) }")
        }
        lines.append("```")
        lines.append("")
        lines.append("代码块之外还有一段说明，用来撑开正文的文本视图。")
        return lines.joined(separator: "\n")
    }

    private static func layout(sources: [String], highlight: Bool) -> Cost {
        var cost = Cost()
        var retained = 0
        for source in sources {
            let piece = autoreleasepool { layoutOne(source, highlight: highlight) }
            cost.add(piece.cost)
            retained += piece.retained
        }
        precondition(retained == cost.prose + cost.code)
        return cost
    }

    private static func layoutOne(_ source: String, highlight: Bool) -> (cost: Cost, retained: Int) {
        var cost = Cost()
        var retained: [NSView] = []
        let segments = MarkdownBody.segments(from: MarkdownParser.parse(source))
        for segment in segments {
            switch segment {
            case .prose(let blocks, let gap):
                let view = MarkdownNSTextView()
                view.render(blocks: blocks, trailingGap: gap, tint: nil)
                _ = view.height(forWidth: 720)
                retained.append(view)
                cost.prose += 1
            case .code(let lang, let code, _):
                guard highlight else { continue }
                let highlightedText = SyntaxHighlight.attributed(code, language: lang)
                let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 720, height: 120))
                view.textStorage?.setAttributedString(NSAttributedString(highlightedText))
                if let container = view.textContainer {
                    view.layoutManager?.ensureLayout(for: container)
                }
                retained.append(view)
                cost.code += 1
            }
        }
        return (cost, retained.count)
    }

    private static func timed(_ body: () -> Cost) -> (milliseconds: Double, cost: Cost) {
        let start = Date()
        let cost = body()
        return (Date().timeIntervalSince(start) * 1000, cost)
    }
}
