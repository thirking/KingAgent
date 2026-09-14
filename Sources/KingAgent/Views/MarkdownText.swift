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
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text(markdown)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Block-level markdown-ish renderer: headings, code fences, lists, bold/code inline.
struct MarkdownBody: View {
    let source: String
    private let blocks: [Block]

    init(source: String) {
        self.source = source
        self.blocks = Self.parse(source)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                view(for: block)
            }
        }
    }

    @ViewBuilder
    private func view(for block: Block) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(text)
                .font(headingFont(level))
                .fontWeight(.semibold)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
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
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.primary.opacity(0.05))
            )
        case .paragraph(let text):
            MarkdownText(markdown: text)
        case .bullets(let items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .top, spacing: 6) {
                        Text("•")
                        MarkdownText(markdown: item)
                    }
                }
            }
        }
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
    }

    static func parse(_ source: String) -> [Block] {
        var blocks: [Block] = []
        var paragraph: [String] = []
        var bullets: [String] = []
        var inCode = false
        var codeLang = ""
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

        for rawLine in source.components(separatedBy: "\n") {
            let line = rawLine
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                if inCode {
                    blocks.append(.code(lang: codeLang, code: codeLines.joined(separator: "\n")))
                    codeLines = []
                    codeLang = ""
                    inCode = false
                } else {
                    flushAll()
                    inCode = true
                    codeLang = String(line.trimmingCharacters(in: .whitespaces).dropFirst(3))
                }
                continue
            }
            if inCode {
                codeLines.append(line)
                continue
            }

            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flushAll()
                continue
            }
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
            paragraph.append(line)
        }
        if inCode {
            blocks.append(.code(lang: codeLang, code: codeLines.joined(separator: "\n")))
        }
        flushAll()
        if blocks.isEmpty && !source.isEmpty {
            blocks.append(.paragraph(source))
        }
        return blocks
    }
}
