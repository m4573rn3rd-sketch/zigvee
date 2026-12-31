import Foundation

/// Splits a chat reply into blocks for display. Works on partly streamed text: an unfinished code fence runs to the end.
enum ChatMarkdown {
    enum Block: Equatable {
        case paragraph(String)
        case heading(level: Int, text: String)
        /// `marker` is ready to show: "•" or "3."
        case item(indent: Int, marker: String, text: String)
        case quote(String)
        case code(language: String, text: String)
        case rule
    }

    static func blocks(_ source: String) -> [Block] {
        var out: [Block] = []
        var paragraph: [String] = []
        func flush() {
            if !paragraph.isEmpty { out.append(.paragraph(paragraph.joined(separator: "\n"))) }
            paragraph = []
        }
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var i = 0
        while i < lines.count {
            let line = lines[i]
            let text = line.trimmingCharacters(in: .whitespaces)
            i += 1
            if let fence = openingFence(text) {
                flush()
                let margin = line.prefix(while: { $0 == " " }).count
                var code: [String] = []
                while i < lines.count {
                    let next = lines[i]
                    i += 1
                    let trimmed = next.trimmingCharacters(in: .whitespaces)
                    if trimmed.count >= fence.count, trimmed.allSatisfy({ $0 == fence.mark }) { break }
                    code.append(String(next.dropFirst(min(margin, next.prefix(while: { $0 == " " }).count))))
                }
                out.append(.code(language: fence.language, text: code.joined(separator: "\n")))
            } else if text.isEmpty {
                flush()
            } else if isRule(text) {
                flush()
                out.append(.rule)
            } else if let heading = heading(text) {
                flush()
                out.append(heading)
            } else if let item = item(line) {
                flush()
                out.append(item)
            } else if text.hasPrefix("> ") || text == ">" {
                flush()
                let words = text.dropFirst().trimmingCharacters(in: .whitespaces)
                if case .quote(let earlier)? = out.last, i >= 2, lines[i - 2].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    out[out.count - 1] = .quote(earlier + "\n" + words)
                } else {
                    out.append(.quote(words))
                }
            } else {
                paragraph.append(line)
            }
        }
        flush()
        return out
    }

    private static func openingFence(_ text: String) -> (mark: Character, count: Int, language: String)? {
        guard let mark = text.first, mark == "`" || mark == "~" else { return nil }
        let count = text.prefix(while: { $0 == mark }).count
        let language = text.dropFirst(count).trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) ?? ""
        guard count >= 3, !language.contains("`") else { return nil }
        return (mark, count, language)
    }

    private static func isRule(_ text: String) -> Bool {
        let marks = text.filter { $0 != " " }
        guard marks.count >= 3, let mark = marks.first, "-*_".contains(mark) else { return false }
        return marks.allSatisfy { $0 == mark }
    }

    private static func heading(_ text: String) -> Block? {
        let level = text.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(level), text.dropFirst(level).first == " " else { return nil }
        let cleanedText = text.dropFirst(level).replacingOccurrences(of: #"\s+#+\s*$"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        return .heading(level: level, text: cleanedText)
    }

    private static func item(_ line: String) -> Block? {
        let text = line.drop(while: { $0 == " " || $0 == "\t" })
        let indent = line.prefix(line.count - text.count).reduce(0) { $0 + ($1 == "\t" ? 4 : 1) } / 2
        if let mark = text.first, "-*+".contains(mark), text.dropFirst().first == " " {
            let words = text.dropFirst(2).trimmingCharacters(in: .whitespaces)
            if words.hasPrefix("[ ] ") {
                return .item(indent: indent, marker: "☐", text: String(words.dropFirst(4)))
            } else if words.lowercased().hasPrefix("[x] ") {
                return .item(indent: indent, marker: "☑", text: String(words.dropFirst(4)))
            } else {
                return .item(indent: indent, marker: "•", text: words)
            }
        }
        let digits = text.prefix(while: { $0.isASCII && $0.isNumber })
        let rest = text.dropFirst(digits.count)
        guard (1...3).contains(digits.count), let mark = rest.first, mark == "." || mark == ")", rest.dropFirst().first == " " else { return nil }
        return .item(indent: indent, marker: "\(digits)\(mark)", text: rest.dropFirst(2).trimmingCharacters(in: .whitespaces))
    }

    #if canImport(Darwin)
    /// Bold, italics, inline code and links. Only web and mail links stay clickable, since the text comes from a model.
    static func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard var result = try? AttributedString(markdown: text, options: options) else { return AttributedString(text) }
        for run in result.runs {
            if let link = run.link, !["http", "https", "mailto"].contains(link.scheme?.lowercased() ?? "") {
                result[run.range].link = nil
            }
        }
        return result
    }
    #endif
}
