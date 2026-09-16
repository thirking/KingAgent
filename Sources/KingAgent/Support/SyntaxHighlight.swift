import SwiftUI

/// 极简语法高亮：只认「注释 / 字符串 / 数字 / 关键字」四类，按围栏语言挑词法表。
/// 认不出的语言原样返回（不高亮）——聊天里的代码块要的是扫一眼能分清结构，不是编译器级准确。
enum SyntaxHighlight {

    static func attributed(_ code: String, language: String) -> AttributedString {
        guard let spec = spec(for: language) else { return AttributedString(code) }

        var out = AttributedString()
        for token in tokens(in: code, spec: spec) {
            var piece = AttributedString(token.text)
            if let color = token.kind.color { piece.foregroundColor = color }
            out.append(piece)
        }
        return out
    }

    // MARK: - 词法表

    private enum Kind {
        case plain
        case comment
        case string
        case number
        case keyword

        var color: Color? {
            switch self {
            case .plain: return nil
            case .comment: return Color(nsColor: .secondaryLabelColor)
            case .string: return Color(nsColor: .systemGreen)
            case .number: return Color(nsColor: .systemOrange)
            case .keyword: return Color(nsColor: .systemPurple)
            }
        }
    }

    private struct Token {
        let text: String
        let kind: Kind
    }

    private struct Spec {
        let keywords: Set<String>
        let lineComments: [String]
        let blockComment: (open: String, close: String)?
        let quotes: [String]
    }

    private static func spec(for language: String) -> Spec? {
        switch language.lowercased() {
        case "swift":
            return Spec(
                keywords: ["func", "let", "var", "if", "else", "guard", "return", "for", "while", "repeat", "in",
                           "struct", "class", "enum", "protocol", "extension", "typealias", "import", "nil", "true",
                           "false", "self", "super", "init", "deinit", "switch", "case", "default", "break",
                           "continue", "fallthrough", "try", "catch", "throw", "throws", "rethrows", "async",
                           "await", "actor", "some", "any", "where", "as", "is", "public", "private", "fileprivate",
                           "internal", "open", "static", "final", "mutating", "lazy", "weak", "unowned", "defer",
                           "do", "with", "set", "get", "willSet", "didSet"],
                lineComments: ["//"],
                blockComment: ("/*", "*/"),
                quotes: ["\""]
            )
        case "python", "py":
            return Spec(
                keywords: ["def", "class", "return", "if", "elif", "else", "for", "while", "in", "not", "and", "or",
                           "import", "from", "as", "with", "try", "except", "finally", "raise", "yield", "lambda",
                           "None", "True", "False", "self", "cls", "pass", "break", "continue", "global", "nonlocal",
                           "assert", "async", "await", "del", "is", "match", "case"],
                lineComments: ["#"],
                blockComment: nil,
                quotes: ["\"\"\"", "'''", "\"", "'"]
            )
        case "javascript", "js", "jsx", "typescript", "ts", "tsx":
            return Spec(
                keywords: ["function", "return", "if", "else", "for", "while", "do", "switch", "case", "default",
                           "break", "continue", "const", "let", "var", "class", "extends", "new", "this", "super",
                           "import", "export", "from", "as", "async", "await", "try", "catch", "finally", "throw",
                           "typeof", "instanceof", "in", "of", "null", "undefined", "true", "false", "void",
                           "yield", "delete", "static", "get", "set", "interface", "type", "enum", "implements",
                           "readonly", "declare", "namespace", "public", "private", "protected", "abstract"],
                lineComments: ["//"],
                blockComment: ("/*", "*/"),
                quotes: ["\"", "'", "`"]
            )
        case "go", "golang":
            return Spec(
                keywords: ["func", "return", "if", "else", "for", "range", "switch", "case", "default", "break",
                           "continue", "var", "const", "type", "struct", "interface", "map", "chan", "go", "defer",
                           "select", "package", "import", "nil", "true", "false", "make", "new", "len", "cap",
                           "append", "error", "string", "int", "int64", "float64", "bool", "byte", "rune"],
                lineComments: ["//"],
                blockComment: ("/*", "*/"),
                quotes: ["\"", "`"]
            )
        case "rust", "rs":
            return Spec(
                keywords: ["fn", "let", "mut", "return", "if", "else", "for", "while", "loop", "match", "struct",
                           "enum", "trait", "impl", "use", "mod", "pub", "crate", "super", "self", "Self", "where",
                           "as", "in", "ref", "move", "async", "await", "dyn", "const", "static", "unsafe", "true",
                           "false", "None", "Some", "Ok", "Err", "type"],
                lineComments: ["//"],
                blockComment: ("/*", "*/"),
                quotes: ["\""]
            )
        case "bash", "sh", "shell", "zsh", "console", "shell-session":
            return Spec(
                keywords: ["if", "then", "elif", "else", "fi", "for", "while", "until", "do", "done", "case", "esac",
                           "function", "in", "return", "export", "local", "readonly", "declare", "source", "alias",
                           "unset", "set", "shift", "trap", "exit", "echo", "printf", "cd", "sudo", "git", "npm",
                           "pnpm", "yarn", "python", "python3", "swift", "docker"],
                lineComments: ["#"],
                blockComment: nil,
                quotes: ["\"", "'"]
            )
        case "json", "jsonc":
            return Spec(
                keywords: ["true", "false", "null"],
                lineComments: [],
                blockComment: nil,
                quotes: ["\""]
            )
        default:
            return nil
        }
    }

    // MARK: - 扫描

    private static func tokens(in code: String, spec: Spec) -> [Token] {
        var out: [Token] = []
        var plain = ""
        var index = code.startIndex

        func flushPlain() {
            guard !plain.isEmpty else { return }
            out.append(Token(text: plain, kind: .plain))
            plain = ""
        }

        while index < code.endIndex {
            let rest = code[index...]

            if spec.lineComments.contains(where: { rest.hasPrefix($0) }) {
                flushPlain()
                let end = rest.firstIndex(of: "\n") ?? code.endIndex
                out.append(Token(text: String(rest[..<end]), kind: .comment))
                index = end
                continue
            }

            if let block = spec.blockComment, rest.hasPrefix(block.open) {
                flushPlain()
                let afterOpen = code.index(index, offsetBy: block.open.count)
                let end = code[afterOpen...].range(of: block.close)?.upperBound ?? code.endIndex
                out.append(Token(text: String(code[index..<end]), kind: .comment))
                index = end
                continue
            }

            if let quote = spec.quotes.first(where: { rest.hasPrefix($0) }) {
                flushPlain()
                var cursor = code.index(index, offsetBy: quote.count)
                while cursor < code.endIndex {
                    if code[cursor] == "\\" {
                        cursor = code.index(cursor, offsetBy: 2, limitedBy: code.endIndex) ?? code.endIndex
                        continue
                    }
                    if code[cursor...].hasPrefix(quote) {
                        cursor = code.index(cursor, offsetBy: quote.count)
                        break
                    }
                    cursor = code.index(after: cursor)
                }
                out.append(Token(text: String(code[index..<cursor]), kind: .string))
                index = cursor
                continue
            }

            if code[index].isNumber {
                // 前面贴着字母/下划线的是标识符的一部分（foo2），不算数字
                let previous = index > code.startIndex ? code[code.index(before: index)] : " "
                if !(previous.isLetter || previous.isNumber || previous == "_") {
                    flushPlain()
                    var cursor = index
                    var isHex = false
                    while cursor < code.endIndex {
                        let character = code[cursor]
                        if character.isNumber || character == "." || character == "_" {
                            cursor = code.index(after: cursor)
                            continue
                        }
                        if (character == "x" || character == "X"), !isHex, code[code.index(before: cursor)] == "0" {
                            isHex = true
                            cursor = code.index(after: cursor)
                            continue
                        }
                        if isHex, character.isHexDigit {
                            cursor = code.index(after: cursor)
                            continue
                        }
                        break
                    }
                    out.append(Token(text: String(code[index..<cursor]), kind: .number))
                    index = cursor
                    continue
                }
            }

            if code[index].isLetter || code[index] == "_" {
                var cursor = index
                while cursor < code.endIndex, code[cursor].isLetter || code[cursor].isNumber || code[cursor] == "_" {
                    cursor = code.index(after: cursor)
                }
                let word = String(code[index..<cursor])
                flushPlain()
                out.append(Token(text: word, kind: spec.keywords.contains(word) ? .keyword : .plain))
                index = cursor
                continue
            }

            plain.append(code[index])
            index = code.index(after: index)
        }

        flushPlain()
        return out
    }
}
