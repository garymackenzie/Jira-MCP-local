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
    /// paragraphs, line breaks, `#` headings, `-`/`*`/`1.` lists, `>` quotes,
    /// fenced code blocks, `---` rules, and inline `code`, **bold**, *italic*,
    /// [links](https://…) and bare URLs.
    public static func document(fromMarkdown markdown: String) -> JSONValue {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [JSONValue] = []
        var paragraph: [String] = []
        var i = 0

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            var content: [JSONValue] = []
            for (n, line) in paragraph.enumerated() {
                if n > 0 { content.append(["type": "hardBreak"]) }
                content.append(contentsOf: inlineNodes(line))
            }
            if !content.isEmpty { blocks.append(["type": "paragraph", "content": .array(content)]) }
            paragraph.removeAll()
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                flushParagraph()
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    code.append(lines[i])
                    i += 1
                }
                i += 1  // skip closing fence
                var node: [String: JSONValue] = ["type": "codeBlock"]
                if !lang.isEmpty { node["attrs"] = ["language": .string(lang)] }
                let text = code.joined(separator: "\n")
                let content: JSONValue = text.isEmpty ? .array([]) : .array([["type": "text", "text": .string(text)]])
                node["content"] = content
                blocks.append(.object(node))
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                i += 1
                continue
            }

            if let heading = headingLevel(trimmed) {
                flushParagraph()
                let text = String(trimmed.drop(while: { $0 == "#" })).trimmingCharacters(in: .whitespaces)
                blocks.append([
                    "type": "heading", "attrs": ["level": .int(heading)], "content": .array(inlineNodes(text)),
                ])
                i += 1
                continue
            }

            if trimmed.count >= 3, trimmed.allSatisfy({ $0 == "-" }) {
                flushParagraph()
                blocks.append(["type": "rule"])
                i += 1
                continue
            }

            if listMarker(trimmed) != nil {
                flushParagraph()
                let ordered = listMarker(trimmed)!.ordered
                var items: [JSONValue] = []
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    guard let marker = listMarker(t), marker.ordered == ordered else { break }
                    let text = String(t.dropFirst(marker.length))
                    items.append([
                        "type": "listItem",
                        "content": [["type": "paragraph", "content": .array(inlineNodes(text))]],
                    ])
                    i += 1
                }
                blocks.append(["type": .string(ordered ? "orderedList" : "bulletList"), "content": .array(items)])
                continue
            }

            if trimmed.hasPrefix(">") {
                flushParagraph()
                var quoted: [String] = []
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    guard t.hasPrefix(">") else { break }
                    quoted.append(String(t.dropFirst()).trimmingCharacters(in: .whitespaces))
                    i += 1
                }
                let inner = document(fromMarkdown: quoted.joined(separator: "\n"))
                blocks.append(["type": "blockquote", "content": inner["content"] ?? []])
                continue
            }

            paragraph.append(line)
            i += 1
        }
        flushParagraph()
        return ["type": "doc", "version": 1, "content": .array(blocks)]
    }

    private static func headingLevel(_ line: String) -> Int? {
        let hashes = line.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(hashes), line.count > hashes,
            line[line.index(line.startIndex, offsetBy: hashes)] == " "
        else { return nil }
        return hashes
    }

    private static func listMarker(_ line: String) -> (ordered: Bool, length: Int)? {
        if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") { return (false, 2) }
        let digits = line.prefix(while: { $0.isNumber })
        if !digits.isEmpty, digits.count <= 4 {
            let rest = line.dropFirst(digits.count)
            if rest.hasPrefix(". ") || rest.hasPrefix(") ") { return (true, digits.count + 2) }
        }
        return nil
    }

    private static let inlinePattern = try! NSRegularExpression(
        pattern: #"`([^`]+)`|\*\*([^*]+)\*\*|\[([^\]]+)\]\((https?://[^)\s]+)\)|(https?://[^\s<>()\[\]]+[^\s<>()\[\].,;:!?'"])|(?<![\w*])\*([^*\s][^*]*?)\*(?![\w*])"#)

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
            } else if let label = group(3), let href = group(4) {
                marked(label, [["type": "link", "attrs": ["href": .string(href)]]])
            } else if let url = group(5) {
                marked(url, [["type": "link", "attrs": ["href": .string(url)]]])
            } else if let em = group(6) {
                marked(em, [["type": "em"]])
            }
            cursor = match.range.location + match.range.length
        }
        plain(ns.substring(from: cursor))
        return nodes
    }
}
