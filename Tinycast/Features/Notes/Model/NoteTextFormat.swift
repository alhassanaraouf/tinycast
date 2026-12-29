import Foundation

/// The text a note can leave Tinycast as; tables stay literal, as the editor shows them.
enum NoteTextFormat: Sendable {
    case markdown, plainText, html

    func render(_ source: String) -> String {
        switch self {
        case .markdown: source
        case .plainText: NoteTextRenderer(source).plainText()
        case .html: NoteTextRenderer(source).html()
        }
    }
}

private struct NoteTextRenderer {
    private let text: NSString
    private let markdown: NoteMarkdown

    init(_ source: String) {
        text = source as NSString
        markdown = NoteMarkdownParser.parse(source)
    }

    // MARK: - Plain text

    func plainText() -> String {
        markdown.lines.compactMap { line -> String? in
            let indent = String(repeating: "    ", count: line.level)
            switch line.kind {
            case .fenceOpen, .fenceClose: return nil
            case .blank: return ""
            case .rule: return "---"
            case .code, .table: return literal(line)
            case .image(let alt, _): return alt
            case .bullet: return indent + "• " + visible(line)
            case .ordered(let number): return indent + "\(number). " + visible(line)
            case .task(let checked): return indent + (checked ? "☑ " : "☐ ") + visible(line)
            case .paragraph, .heading, .quote: return visible(line)
            }
        }.joined(separator: "\n")
    }

    private func visible(_ line: NoteMarkdown.Line) -> String {
        NoteTitle.visibleText(of: line, in: markdown, text: text)
    }

    /// The whole line without its terminator, indentation included.
    private func literal(_ line: NoteMarkdown.Line) -> String {
        text.substring(with: NSRange(line.range.location..<NSMaxRange(line.contentRange)))
    }

    // MARK: - HTML

    func html() -> String {
        var output = ""
        var lists: [(level: Int, tag: String)] = []
        /// What the open run of lines ends with; a line of another kind closes it first.
        var closing: String?

        func closeRun() {
            output += closing ?? ""
            closing = nil
        }
        func closeLists(deeperThan level: Int) {
            while let last = lists.last, last.level > level {
                output += "</li></\(last.tag)>"
                lists.removeLast()
            }
        }
        func append(_ content: String, opening: String, separator: String, closing end: String) {
            if closing == end {
                output += separator
            } else {
                closeRun()
                closeLists(deeperThan: -1)
                output += opening
                closing = end
            }
            output += content
        }

        for line in markdown.lines {
            switch line.kind {
            case .blank:
                closeRun()
            case .paragraph:
                append(inline(line), opening: "<p>", separator: "<br>\n", closing: "</p>\n")
            case .quote:
                append(
                    inline(line), opening: "<blockquote>", separator: "<br>\n",
                    closing: "</blockquote>\n")
            case .table:
                append(
                    Self.escaped(literal(line)), opening: "<pre>", separator: "\n",
                    closing: "</pre>\n")
            case .fenceOpen(let language):
                closeRun()
                closeLists(deeperThan: -1)
                let name = language.map { " class=\"language-\(Self.escaped($0))\"" } ?? ""
                output += "<pre><code\(name)>"
                closing = "</code></pre>\n"
            case .code:
                output += Self.escaped(literal(line)) + "\n"
            case .fenceClose:
                closeRun()
            case .image(let alt, let destination):
                closeRun()
                closeLists(deeperThan: -1)
                output +=
                    "<p><img src=\"\(Self.escaped(destination))\" alt=\"\(Self.escaped(alt))\"></p>\n"
            case .heading(let level):
                closeRun()
                closeLists(deeperThan: -1)
                output += "<h\(level)>\(inline(line))</h\(level)>\n"
            case .rule:
                closeRun()
                closeLists(deeperThan: -1)
                output += "<hr>\n"
            case .bullet, .ordered, .task:
                closeRun()
                var tag = "ul"
                var opening = "<ul>"
                var box = ""
                if case .ordered(let number) = line.kind {
                    tag = "ol"
                    opening = number == 1 ? "<ol>" : "<ol start=\"\(number)\">"
                }
                if case .task(let checked) = line.kind {
                    box = "<input type=\"checkbox\" disabled\(checked ? " checked" : "")> "
                }
                closeLists(deeperThan: line.level)
                if let last = lists.last, last.level == line.level, last.tag == tag {
                    output += "</li>\n"
                } else {
                    closeLists(deeperThan: line.level - 1)
                    output += opening
                    lists.append((line.level, tag))
                }
                output += "<li>" + box + inline(line)
            }
        }
        closeRun()
        closeLists(deeperThan: -1)
        return output.trimmingCharacters(in: .newlines)
    }

    private func inline(_ line: NoteMarkdown.Line) -> String {
        inline(line.contentRange, markdown.inlines(of: line))
    }

    /// Outer spans come first, so whatever starts inside one is rendered by the recursion.
    private func inline(_ range: NSRange, _ spans: [NoteMarkdown.Inline]) -> String {
        var output = ""
        var cursor = range.location
        for (index, span) in spans.enumerated()
        where span.range.location >= cursor && NSMaxRange(span.range) <= NSMaxRange(range) {
            output += escaped(cursor..<span.range.location)
            let content = inline(span.contentRange, Array(spans[(index + 1)...]))
            let (open, close) = Self.tags(for: span.kind, content: text.substring(with: span.contentRange))
            output += open + content + close
            cursor = NSMaxRange(span.range)
        }
        return output + escaped(cursor..<NSMaxRange(range))
    }

    private static func tags(
        for kind: NoteMarkdown.Inline.Kind, content: String
    ) -> (open: String, close: String) {
        switch kind {
        case .strong: ("<strong>", "</strong>")
        case .emphasis: ("<em>", "</em>")
        case .strongEmphasis: ("<strong><em>", "</em></strong>")
        case .strikethrough: ("<del>", "</del>")
        case .code: ("<code>", "</code>")
        case .link(let destination): anchor(destination)
        case .autolink: anchor(content)
        }
    }

    /// Only the schemes the editor opens, so a note can never carry a script into a page.
    private static func anchor(_ destination: String) -> (open: String, close: String) {
        guard let scheme = URL(string: destination)?.scheme?.lowercased(),
            ["http", "https", "mailto"].contains(scheme)
        else { return ("", "") }
        return ("<a href=\"\(escaped(destination))\">", "</a>")
    }

    private func escaped(_ range: Range<Int>) -> String {
        Self.escaped(text.substring(with: NSRange(range)))
    }

    private static func escaped(_ string: String) -> String {
        string.replacing("&", with: "&amp;").replacing("<", with: "&lt;")
            .replacing(">", with: "&gt;").replacing("\"", with: "&quot;")
    }
}
