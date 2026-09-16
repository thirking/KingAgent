import SwiftUI

/// Minimal Markdown renderer using AttributedString (macOS 12+).
struct MarkdownText: View {
    let markdown: String

    var body: some View {
        if let attributed = try? AttributedString(
            markdown: markdown,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            Text(attributed)
                .lineSpacing(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text(markdown)
                .lineSpacing(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Block-level markdown-ish renderer: headings, code fences, lists, bold/code inline.
struct MarkdownBody: View {
    let source: String
    private let blocks: [Block]

    /// 正文阅读宽度：窗口再宽也不让一行拉到近百字。聊天区和子代理面板都按它收窄。
    static let maxContentWidth: CGFloat = 720

    init(source: String) {
        self.source = source
        self.blocks = Self.parse(source)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                view(for: block)
                    .padding(.top, index == 0 ? 0 : topSpacing(before: block))
            }
        }
    }

    /// 标题上方的留白大于下方，层级靠留白就能看出来；其余块之间留一段呼吸。
    private func topSpacing(before block: Block) -> CGFloat {
        switch block {
        case .heading: return 20
        default: return 12
        }
    }

    @ViewBuilder
    private func view(for block: Block) -> some View {
        switch block {
        case .heading(let level, let text):
            MarkdownText(markdown: text)
                .font(headingFont(level))
                .fontWeight(.semibold)
        case .code(let lang, let code):
            VStack(alignment: .leading, spacing: 4) {
                if !lang.isEmpty {
                    Text(lang)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(code)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(10)
                        .fixedSize()
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.primary.opacity(0.05))
            )
        case .paragraph(let text):
            MarkdownText(markdown: text)
        case .bullets(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .top, spacing: 6) {
                        Text("•")
                        MarkdownText(markdown: item)
                    }
                }
            }
        case .table(let header, let alignments, let rows):
            Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 6) {
                GridRow {
                    ForEach(Array(header.enumerated()), id: \.offset) { index, cell in
                        tableCell(cell, alignment: alignments[index])
                            .fontWeight(.semibold)
                    }
                }
                Divider().gridCellUnsizedAxes(.horizontal)
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { index, cell in
                            tableCell(cell, alignment: alignments[index])
                        }
                    }
                }
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.primary.opacity(0.05))
            )
        }
    }

    /// 单元格撑满列宽，列对齐才有可见效果。
    private func tableCell(_ text: String, alignment: ColumnAlignment) -> some View {
        MarkdownText(markdown: text)
            .frame(maxWidth: .infinity, alignment: alignment.frameAlignment)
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

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .title2
        case 2: return .title3
        case 3: return .headline
        default: return .subheadline
        }
    }

    enum Block: Hashable {
        case heading(level: Int, text: String)
        case code(lang: String, code: String)
        case paragraph(String)
        case bullets([String])
        case table(header: [String], alignments: [ColumnAlignment], rows: [[String]])
    }

    enum ColumnAlignment: Hashable {
        case leading, center, trailing

        var frameAlignment: Alignment {
            switch self {
            case .leading: return .leading
            case .center: return .center
            case .trailing: return .trailing
            }
        }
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
