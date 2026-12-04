import Foundation

/// Conversion between Atlassian Document Format (used by Jira Cloud for
/// descriptions and comments) and Markdown-flavoured plain text, which is
/// what Claude reads and writes most naturally.
public enum ADF {

    // MARK: - ADF → text

    /// Renders an ADF document (or any ADF node) as readable Markdown-ish text.
    /// Non-ADF values are passed through: strings are returned as-is.
    public static func text(from node: JSONValue?) -> String {
        guard let node else { return "" }
        if let s = node.stringValue { return s }
        guard node["type"] != nil || node["content"] != nil else { return "" }
        return renderBlock(node, depth: 0).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func children(_ node: JSONValue) -> [JSONValue] {
        node["content"]?.arrayValue ?? []
    }

    private static func renderBlocks(_ nodes: [JSONValue], depth: Int, separator: String = "\n\n") -> String {
        nodes.map { renderBlock($0, depth: depth) }.filter { !$0.isEmpty }.joined(separator: separator)
    }

    private static func renderBlock(_ node: JSONValue, depth: Int) -> String {
        let type = node["type"]?.stringValue ?? ""
        let attrs = node["attrs"]
        switch type {
        case "doc":
            return renderBlocks(children(node), depth: depth)
        case "paragraph":
            return renderInline(children(node))
        case "heading":
            let level = max(1, min(6, attrs?["level"]?.intValue ?? 1))
            return String(repeating: "#", count: level) + " " + renderInline(children(node))
        case "bulletList":
            return children(node).map { item in
                String(repeating: "  ", count: depth) + "- " + renderListItem(item, depth: depth)
            }.joined(separator: "\n")
        case "orderedList":
            let start = attrs?["order"]?.intValue ?? 1
            return children(node).enumerated().map { i, item in
                String(repeating: "  ", count: depth) + "\(start + i). " + renderListItem(item, depth: depth)
            }.joined(separator: "\n")
        case "taskList", "decisionList":
            return children(node).map { item in
                // ADF nests task lists directly inside the parent list.
                if ["taskList", "decisionList"].contains(item["type"]?.stringValue ?? "") {
                    return renderBlock(item, depth: depth + 1)
                }
                let done = item["attrs"]?["state"]?.stringValue == "DONE" || item["attrs"]?["state"]?.stringValue == "DECIDED"
                return String(repeating: "  ", count: depth) + (done ? "- [x] " : "- [ ] ") + renderInline(children(item))
            }.joined(separator: "\n")
        case "listItem":
            return renderListItem(node, depth: depth)
        case "codeBlock":
            let lang = attrs?["language"]?.stringValue ?? ""
            let code = children(node).compactMap { $0["text"]?.stringValue }.joined()
            return "```\(lang)\n\(code)\n```"
        case "blockquote":
            return renderBlocks(children(node), depth: depth)
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { "> " + $0 }.joined(separator: "\n")
        case "rule":
            return "---"
        case "panel":
            let kind = attrs?["panelType"]?.stringValue ?? "info"
            return "[\(kind.uppercased())] " + renderBlocks(children(node), depth: depth)
        case "expand", "nestedExpand":
            let title = attrs?["title"]?.stringValue ?? ""
            let body = renderBlocks(children(node), depth: depth)
            return title.isEmpty ? body : "▸ \(title)\n\(body)"
        case "table":
            let rows = children(node).map { row in
                "| " + children(row).map { cell in
                    renderBlocks(children(cell), depth: 0, separator: " ").replacingOccurrences(of: "\n", with: " ")
                }.joined(separator: " | ") + " |"
            }
            guard let first = rows.first else { return "" }
            let columns = children(children(node)[0]).count
            let divider = "|" + String(repeating: " --- |", count: max(1, columns))
            return ([first, divider] + rows.dropFirst()).joined(separator: "\n")
        case "mediaSingle", "mediaGroup":
            return renderBlocks(children(node), depth: depth, separator: "\n")
        case "media", "mediaInline":
            let name = attrs?["alt"]?.stringValue ?? attrs?["id"]?.stringValue ?? "file"
            return "[attachment: \(name)]"
        case "blockCard", "embedCard":
            return attrs?["url"]?.stringValue ?? ""
        case "text", "hardBreak", "mention", "emoji", "inlineCard", "date", "status":
            return renderInline([node])
        default:
            // Unknown node: render whatever content it has.
            let kids = children(node)
            if kids.contains(where: { isInline($0) }) { return renderInline(kids) }
            return renderBlocks(kids, depth: depth)
        }
    }

    private static func renderListItem(_ item: JSONValue, depth: Int) -> String {
        var parts: [String] = []
        for child in children(item) {
            let type = child["type"]?.stringValue ?? ""
            if ["bulletList", "orderedList", "taskList"].contains(type) {
                parts.append("\n" + renderBlock(child, depth: depth + 1))
            } else {
                let rendered = renderBlock(child, depth: depth + 1)
                parts.append(parts.isEmpty ? rendered : "\n" + String(repeating: "  ", count: depth + 1) + rendered)
            }
        }
        return parts.joined()
    }

    private static func isInline(_ node: JSONValue) -> Bool {
        ["text", "hardBreak", "mention", "emoji", "inlineCard", "date", "status", "mediaInline", "placeholder"]
            .contains(node["type"]?.stringValue ?? "")
    }

    private static func renderInline(_ nodes: [JSONValue]) -> String {
        var out = ""
        for node in nodes {
            let attrs = node["attrs"]
            switch node["type"]?.stringValue ?? "" {
            case "text":
                out += applyMarks(node["text"]?.stringValue ?? "", marks: node["marks"]?.arrayValue ?? [])
            case "hardBreak":
                out += "\n"
            case "mention":
                let text = attrs?["text"]?.stringValue ?? attrs?["id"]?.stringValue ?? "someone"
                out += text.hasPrefix("@") ? text : "@" + text
            case "emoji":
                out += attrs?["text"]?.stringValue ?? attrs?["shortName"]?.stringValue ?? ""
            case "inlineCard":
                out += attrs?["url"]?.stringValue ?? ""
            case "date":
                if let ts = attrs?["timestamp"]?.displayString, let ms = Double(ts) {
                    let f = ISO8601DateFormatter()
                    f.formatOptions = [.withFullDate]
                    out += f.string(from: Date(timeIntervalSince1970: ms / 1000))
                }
            case "status":
                out += "[" + (attrs?["text"]?.stringValue ?? "") + "]"
            case "mediaInline":
                out += "[attachment]"
            default:
                out += renderInline(children(node))
            }
        }
        return out
    }

    private static func applyMarks(_ text: String, marks: [JSONValue]) -> String {
        var result = text
        var href: String?
        for mark in marks {
            switch mark["type"]?.stringValue ?? "" {
            case "code": result = "`\(result)`"
            case "strong": result = "**\(result)**"
            case "em": result = "*\(result)*"
            case "strike": result = "~~\(result)~~"
            case "link": href = mark["attrs"]?["href"]?.stringValue
            default: break
            }
        }
        if let href, href != text { result = "[\(result)](\(href))" }
        return result
    }

    // MARK: - text → ADF

    /// Builds an ADF document from Markdown-flavoured text. Supports
    /// paragraphs, line breaks, `#` headings, `-`/`*`/`1.` lists (nested by
    /// indentation, ordered lists may start at any number), `- [ ]`/`- [x]`
    /// task lists, `>` quotes, fenced code blocks, `---` rules, and inline
    /// `code`, **bold**, *italic*, ~~strike~~, [links](https://…) and bare URLs.
    /// It reads back what `text(from:)` writes, so a round trip keeps structure.
    public static func document(fromMarkdown markdown: String) -> JSONValue {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var parser = MarkdownBlockParser(lines: lines)
        return ["type": "doc", "version": 1, "content": .array(parser.parse(allowTasks: true))]
    }

    /// Line-oriented Markdown block parser. `i` is the next unread line.
    private struct MarkdownBlockParser {
        let lines: [String]
        var i = 0

        init(lines: [String]) { self.lines = lines }

        /// Parses all remaining lines into ADF block nodes. `allowTasks` is
        /// false where ADF does not allow task lists (inside quotes); there
        /// `- [ ] x` stays a bullet item with literal text.
        mutating func parse(allowTasks: Bool) -> [JSONValue] {
            var blocks: [JSONValue] = []
            var paragraph: [String] = []

            func flushParagraph() {
                guard !paragraph.isEmpty else { return }
                var content: [JSONValue] = []
                for (n, line) in paragraph.enumerated() {
                    if n > 0 { content.append(["type": "hardBreak"]) }
                    content.append(contentsOf: ADF.inlineNodes(line))
                }
                if !content.isEmpty { blocks.append(["type": "paragraph", "content": .array(content)]) }
                paragraph.removeAll()
            }

            while i < lines.count {
                let line = lines[i]
                let trimmed = line.trimmingCharacters(in: .whitespaces)

                if trimmed.isEmpty {
                    flushParagraph()
                    i += 1
                } else if trimmed.hasPrefix("```") {
                    flushParagraph()
                    blocks.append(codeBlock())
                } else if let level = ADF.headingLevel(trimmed) {
                    flushParagraph()
                    let text = String(trimmed.drop(while: { $0 == "#" })).trimmingCharacters(in: .whitespaces)
                    blocks.append(["type": "heading", "attrs": ["level": .int(level)], "content": .array(ADF.inlineNodes(text))])
                    i += 1
                } else if trimmed.count >= 3, trimmed.allSatisfy({ $0 == "-" }) {
                    flushParagraph()
                    blocks.append(["type": "rule"])
                    i += 1
                } else if let item = ADF.listLine(line, allowTasks: allowTasks),
                    // As in CommonMark, only an ordered list starting at 1 may
                    // interrupt a paragraph ("in\n2. quarter" stays text).
                    !(item.kind == .ordered && item.number != 1 && !paragraph.isEmpty)
                {
                    flushParagraph()
                    blocks.append(list(allowTasks: allowTasks))
                } else if trimmed.hasPrefix(">") {
                    flushParagraph()
                    if let quote = blockquote() { blocks.append(quote) }
                } else {
                    paragraph.append(line)
                    i += 1
                }
            }
            flushParagraph()
            return blocks
        }

        /// A fenced code block starting at line `i`.
        mutating func codeBlock() -> JSONValue {
            let fence = lines[i].trimmingCharacters(in: .whitespaces)
            let lang = String(fence.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            var code: [String] = []
            i += 1
            while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                code.append(lines[i])
                i += 1
            }
            i += 1  // skip the closing fence
            var node: [String: JSONValue] = ["type": "codeBlock"]
            if !lang.isEmpty { node["attrs"] = ["language": .string(lang)] }
            let text = code.joined(separator: "\n")
            let content: JSONValue = text.isEmpty ? .array([]) : .array([["type": "text", "text": .string(text)]])
            node["content"] = content
            return .object(node)
        }

        /// A list starting at line `i` (which must be a list line). Items at
        /// the first line's indentation belong to this list and must be of
        /// the same kind; a change of kind (e.g. bullets → tasks) ends it, so
        /// the caller starts a separate list. More deeply indented items form
        /// a nested list:
        /// - in bullet/ordered lists it goes inside the previous item, after
        ///   its paragraph. Task lists inside list items are not valid in
        ///   every ADF schema version, so nested `- [ ]` lines stay bullet
        ///   items with literal text (which renders back identically);
        /// - in task lists only nested task items are possible (a nested
        ///   taskList directly inside the taskList); anything else ends the
        ///   task list and is parsed as a list of its own.
        mutating func list(allowTasks: Bool) -> JSONValue {
            guard let first = ADF.listLine(lines[i], allowTasks: allowTasks) else {
                i += 1  // not reached: callers only start a list on a list line
                return ["type": "paragraph", "content": []]
            }
            var entries: [JSONValue] = []
            while i < lines.count, let item = ADF.listLine(lines[i], allowTasks: allowTasks), item.indent >= first.indent {
                if item.indent > first.indent {
                    if first.kind == .task {
                        guard item.kind == .task else { break }
                        entries.append(list(allowTasks: true))
                    } else {
                        guard case .object(var parent)? = entries.popLast() else { break }
                        let nested = list(allowTasks: false)
                        parent["content"] = .array((parent["content"]?.arrayValue ?? []) + [nested])
                        entries.append(.object(parent))
                    }
                    continue
                }
                guard item.kind == first.kind else { break }
                entries.append(ADF.listEntry(item))
                i += 1
            }
            switch first.kind {
            case .bullet:
                return ["type": "bulletList", "content": .array(entries)]
            case .ordered:
                var node: [String: JSONValue] = ["type": "orderedList", "content": .array(entries)]
                if first.number != 1 { node["attrs"] = ["order": .int(first.number)] }
                return .object(node)
            case .task:
                return ["type": "taskList", "attrs": ["localId": .string(UUID().uuidString)], "content": .array(entries)]
            }
        }

        /// A `>` quote starting at line `i`, or nil if it would be empty.
        mutating func blockquote() -> JSONValue? {
            var quoted: [String] = []
            while i < lines.count {
                let t = lines[i].trimmingCharacters(in: .whitespaces)
                guard t.hasPrefix(">") else { break }
                // Drop the marker and one following space only, so nested
                // list indentation inside the quote survives.
                var rest = t.dropFirst()
                if rest.hasPrefix(" ") { rest = rest.dropFirst() }
                quoted.append(String(rest))
                i += 1
            }
            var inner = MarkdownBlockParser(lines: quoted)
            let content = ADF.blockquoteContent(inner.parse(allowTasks: false))
            guard !content.isEmpty else { return nil }
            return ["type": "blockquote", "content": .array(content)]
        }
    }

    /// ADF allows only paragraphs, lists and code blocks (and media) inside a
    /// blockquote; Jira Cloud rejects anything else with HTTP 400. Headings
    /// become bold paragraphs, nested quotes are flattened and rules dropped.
    static func blockquoteContent(_ blocks: [JSONValue]) -> [JSONValue] {
        blocks.flatMap { block -> [JSONValue] in
            switch block["type"]?.stringValue ?? "" {
            case "paragraph", "bulletList", "orderedList", "codeBlock":
                return [block]
            case "heading":
                return [["type": "paragraph", "content": .array(children(block).map(addingStrong))]]
            case "blockquote":
                return blockquoteContent(children(block))
            default:  // "rule", and anything else ADF forbids in a quote
                return []
            }
        }
    }

    /// Adds a strong mark to a text node. Code text is left alone: ADF does
    /// not allow `code` to be combined with other formatting marks.
    private static func addingStrong(_ node: JSONValue) -> JSONValue {
        guard case .object(var o) = node, o["type"]?.stringValue == "text" else { return node }
        var marks = o["marks"]?.arrayValue ?? []
        let types = marks.compactMap { $0["type"]?.stringValue }
        if types.contains("code") || types.contains("strong") { return node }
        marks.append(["type": "strong"])
        o["marks"] = .array(marks)
        return .object(o)
    }

    private static func headingLevel(_ line: String) -> Int? {
        let hashes = line.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(hashes), line.count > hashes,
            line[line.index(line.startIndex, offsetBy: hashes)] == " "
        else { return nil }
        return hashes
    }

    /// One line of a Markdown list.
    struct ListLine {
        enum Kind { case bullet, ordered, task }
        var kind: Kind
        /// Leading whitespace width (a tab counts as 4).
        var indent: Int
        /// The first number of an ordered item.
        var number: Int = 1
        /// Whether a task item is checked.
        var done: Bool = false
        /// The item's text after the marker.
        var text: String
    }

    /// Recognises a list item line:
    /// - bullets: `- `, `* ` or `• `;
    /// - task items (when `allowTasks`): a bullet followed by `[ ]`, `[x]` or `[X]`;
    /// - ordered items: 1-3 ASCII digits followed by `. ` or `) `. The limit
    ///   is deliberate: a line starting with a year or other large number
    ///   ("2024. A good year") is far more likely prose than a list.
    static func listLine(_ line: String, allowTasks: Bool) -> ListLine? {
        var indent = 0
        for ch in line {
            if ch == " " {
                indent += 1
            } else if ch == "\t" {
                indent += 4
            } else {
                break
            }
        }
        let body = line.drop(while: { $0 == " " || $0 == "\t" })
        for bullet in ["- ", "* ", "• "] where body.hasPrefix(bullet) {
            let text = String(body.dropFirst(bullet.count))
            if allowTasks, let task = taskItem(text) {
                return ListLine(kind: .task, indent: indent, done: task.done, text: task.text)
            }
            return ListLine(kind: .bullet, indent: indent, text: text)
        }
        let digits = body.prefix(while: { $0.isASCII && $0.isNumber })
        guard (1...3).contains(digits.count), let number = Int(digits) else { return nil }
        let rest = body.dropFirst(digits.count)
        guard rest.hasPrefix(". ") || rest.hasPrefix(") ") else { return nil }
        return ListLine(kind: .ordered, indent: indent, number: number, text: String(rest.dropFirst(2)))
    }

    /// Splits `[ ] text` / `[x] text` into the checkbox state and the text.
    private static func taskItem(_ text: String) -> (done: Bool, text: String)? {
        for (box, done) in [("[ ]", false), ("[x]", true), ("[X]", true)] where text.hasPrefix(box) {
            let rest = text.dropFirst(box.count)
            if rest.isEmpty { return (done, "") }
            if rest.hasPrefix(" ") { return (done, String(rest.dropFirst())) }
        }
        return nil
    }

    /// The ADF node for one list line: a taskItem (inline content) or a
    /// listItem (a paragraph; nested lists are appended by the parser).
    private static func listEntry(_ item: ListLine) -> JSONValue {
        let inline = inlineNodes(item.text)
        if item.kind == .task {
            return [
                "type": "taskItem",
                "attrs": ["localId": .string(UUID().uuidString), "state": .string(item.done ? "DONE" : "TODO")],
                "content": .array(inline),
            ]
        }
        return ["type": "listItem", "content": [["type": "paragraph", "content": .array(inline)]]]
    }

    private static let inlinePattern = try! NSRegularExpression(
        pattern: #"`([^`]+)`|\*\*([^*]+)\*\*|~~([^~]+)~~|\[([^\]]+)\]\((https?://[^)\s]+)\)|(https?://[^\s<>()\[\]]+[^\s<>()\[\].,;:!?'"])|(?<![\w*])\*([^*\s][^*]*?)\*(?![\w*])"#)

    /// Splits a line into ADF text nodes with marks.
    static func inlineNodes(_ text: String) -> [JSONValue] {
        var nodes: [JSONValue] = []
        let ns = text as NSString
        var cursor = 0

        func plain(_ s: String) {
            if !s.isEmpty { nodes.append(["type": "text", "text": .string(s)]) }
        }
        func marked(_ s: String, _ marks: [JSONValue]) {
            if !s.isEmpty { nodes.append(["type": "text", "text": .string(s), "marks": .array(marks)]) }
        }

        for match in inlinePattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            plain(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            func group(_ n: Int) -> String? {
                let r = match.range(at: n)
                return r.location == NSNotFound ? nil : ns.substring(with: r)
            }
            if let code = group(1) {
                marked(code, [["type": "code"]])
            } else if let bold = group(2) {
                marked(bold, [["type": "strong"]])
            } else if let strike = group(3) {
                marked(strike, [["type": "strike"]])
            } else if let label = group(4), let href = group(5) {
                marked(label, [["type": "link", "attrs": ["href": .string(href)]]])
            } else if let url = group(6) {
                marked(url, [["type": "link", "attrs": ["href": .string(url)]]])
            } else if let em = group(7) {
                marked(em, [["type": "em"]])
            }
            cursor = match.range.location + match.range.length
        }
        plain(ns.substring(from: cursor))
        return nodes
    }
}
