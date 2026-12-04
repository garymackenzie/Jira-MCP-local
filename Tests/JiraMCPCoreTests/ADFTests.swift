import Foundation
import XCTest

@testable import JiraMCPCore

final class ADFTests: XCTestCase {
    func testRendersCommonNodes() throws {
        let doc = try JSONValue.decode(
            #"""
            {"type":"doc","version":1,"content":[
              {"type":"heading","attrs":{"level":2},"content":[{"type":"text","text":"Steps"}]},
              {"type":"paragraph","content":[
                {"type":"text","text":"Hello "},
                {"type":"text","text":"world","marks":[{"type":"strong"}]},
                {"type":"hardBreak"},
                {"type":"mention","attrs":{"id":"1","text":"@Ann"}},
                {"type":"text","text":" see "},
                {"type":"text","text":"docs","marks":[{"type":"link","attrs":{"href":"https://x.io"}}]}
              ]},
              {"type":"bulletList","content":[
                {"type":"listItem","content":[{"type":"paragraph","content":[{"type":"text","text":"one"}]}]},
                {"type":"listItem","content":[{"type":"paragraph","content":[{"type":"text","text":"two"}]},
                  {"type":"orderedList","content":[{"type":"listItem","content":[{"type":"paragraph","content":[{"type":"text","text":"nested"}]}]}]}]}
              ]},
              {"type":"codeBlock","attrs":{"language":"swift"},"content":[{"type":"text","text":"let x = 1"}]}
            ]}
            """#)
        let text = ADF.text(from: doc)
        XCTAssertEqual(
            text,
            """
            ## Steps

            Hello **world**
            @Ann see [docs](https://x.io)

            - one
            - two
              1. nested

            ```swift
            let x = 1
            ```
            """)
    }

    func testPassesThroughPlainStrings() {
        XCTAssertEqual(ADF.text(from: .string("plain wiki *text*")), "plain wiki *text*")
        XCTAssertEqual(ADF.text(from: nil), "")
    }

    func testBuildsDocumentFromMarkdown() {
        let doc = ADF.document(fromMarkdown: "# Title\n\nLine one\nline `two` with **bold**\n\n- a\n- b\n\n```\ncode\n```\nSee https://example.com.")
        XCTAssertEqual(doc["type"], "doc")
        XCTAssertEqual(doc["version"], 1)
        let blocks = doc["content"]?.arrayValue ?? []
        XCTAssertEqual(blocks.map { $0["type"]?.stringValue ?? "" }, ["heading", "paragraph", "bulletList", "codeBlock", "paragraph"])
        XCTAssertEqual(blocks[0]["attrs"]?["level"], 1)
        let para = blocks[1]["content"]?.arrayValue ?? []
        XCTAssertTrue(para.contains { $0["type"] == "hardBreak" })
        XCTAssertTrue(para.contains { $0["text"] == "two" && $0["marks"]?[0]?["type"] == "code" })
        XCTAssertTrue(para.contains { $0["text"] == "bold" && $0["marks"]?[0]?["type"] == "strong" })
        XCTAssertEqual(blocks[2]["content"]?.arrayValue?.count, 2)
        XCTAssertEqual(blocks[3]["content"]?[0]?["text"], "code")
        let link = blocks[4]["content"]?.arrayValue?.first { $0["marks"] != nil }
        XCTAssertEqual(link?["text"], "https://example.com")
        XCTAssertEqual(link?["marks"]?[0]?["attrs"]?["href"], "https://example.com")
    }

    func testRoundTripKeepsMeaning() {
        let markdown = "Intro paragraph\n\n1. first\n2. second\n\n> quoted"
        XCTAssertEqual(ADF.text(from: ADF.document(fromMarkdown: markdown)), "Intro paragraph\n\n1. first\n2. second\n\n> quoted")
    }

    func testEmptyTextProducesValidDocument() {
        let doc = ADF.document(fromMarkdown: "")
        XCTAssertEqual(doc["content"], [])
    }

    // MARK: - Round trips (Markdown written by ADF.text must parse back)

    private func types(_ nodes: JSONValue?) -> [String] {
        (nodes?.arrayValue ?? []).map { $0["type"]?.stringValue ?? "" }
    }

    private func roundTrip(_ doc: JSONValue, file: StaticString = #filePath, line: UInt = #line) -> (text: String, parsed: JSONValue) {
        let text = ADF.text(from: doc)
        let parsed = ADF.document(fromMarkdown: text)
        XCTAssertEqual(ADF.text(from: parsed), text, "round trip changed the text", file: file, line: line)
        return (text, parsed)
    }

    func testNestedListsRoundTrip() throws {
        let doc = try JSONValue.decode(
            #"""
            {"type":"doc","version":1,"content":[{"type":"bulletList","content":[
              {"type":"listItem","content":[{"type":"paragraph","content":[{"type":"text","text":"one"}]}]},
              {"type":"listItem","content":[{"type":"paragraph","content":[{"type":"text","text":"two"}]},
                {"type":"orderedList","content":[{"type":"listItem","content":[
                  {"type":"paragraph","content":[{"type":"text","text":"nested"}]},
                  {"type":"bulletList","content":[{"type":"listItem","content":[{"type":"paragraph","content":[{"type":"text","text":"deep"}]}]}]}
                ]}]}]},
              {"type":"listItem","content":[{"type":"paragraph","content":[{"type":"text","text":"three"}]}]}
            ]}]}
            """#)
        let (text, parsed) = roundTrip(doc)
        XCTAssertEqual(text, "- one\n- two\n  1. nested\n    - deep\n- three")
        let blocks = parsed["content"]
        XCTAssertEqual(types(blocks), ["bulletList"])
        let items = blocks?[0]?["content"]
        XCTAssertEqual(items?.arrayValue?.count, 3)
        // The nested list sits inside "two", after its paragraph.
        XCTAssertEqual(types(items?[1]?["content"]), ["paragraph", "orderedList"])
        let nestedItem = items?[1]?["content"]?[1]?["content"]?[0]
        XCTAssertEqual(types(nestedItem?["content"]), ["paragraph", "bulletList"])
        XCTAssertEqual(nestedItem?["content"]?[1]?["content"]?[0]?["content"]?[0]?["content"]?[0]?["text"], "deep")
    }

    func testStrikeRoundTrip() {
        let doc: JSONValue = ["type": "doc", "version": 1, "content": [[
            "type": "paragraph",
            "content": [["type": "text", "text": "gone", "marks": [["type": "strike"]]], ["type": "text", "text": " kept"]],
        ]]]
        let (text, parsed) = roundTrip(doc)
        XCTAssertEqual(text, "~~gone~~ kept")
        let para = parsed["content"]?[0]?["content"]
        XCTAssertEqual(para?[0]?["text"], "gone")
        XCTAssertEqual(para?[0]?["marks"]?[0]?["type"], "strike")
        XCTAssertEqual(para?[1]?["text"], " kept")
    }

    func testTaskListRoundTrip() {
        let doc: JSONValue = ["type": "doc", "version": 1, "content": [[
            "type": "taskList", "attrs": ["localId": "l1"],
            "content": [
                ["type": "taskItem", "attrs": ["localId": "a", "state": "TODO"], "content": [["type": "text", "text": "write"]]],
                ["type": "taskItem", "attrs": ["localId": "b", "state": "DONE"], "content": [["type": "text", "text": "review"]]],
                ["type": "taskList", "attrs": ["localId": "l2"], "content": [
                    ["type": "taskItem", "attrs": ["localId": "c", "state": "TODO"], "content": [["type": "text", "text": "sub"]]],
                ]],
            ],
        ]]]
        let (text, parsed) = roundTrip(doc)
        XCTAssertEqual(text, "- [ ] write\n- [x] review\n  - [ ] sub")
        let list = parsed["content"]?[0]
        XCTAssertEqual(list?["type"], "taskList")
        XCTAssertFalse(list?["attrs"]?["localId"]?.stringValue?.isEmpty ?? true)
        XCTAssertEqual(types(list?["content"]), ["taskItem", "taskItem", "taskList"])
        XCTAssertEqual(list?["content"]?[0]?["attrs"]?["state"], "TODO")
        XCTAssertEqual(list?["content"]?[1]?["attrs"]?["state"], "DONE")
        XCTAssertFalse(list?["content"]?[1]?["attrs"]?["localId"]?.stringValue?.isEmpty ?? true)
        // taskItem content is inline nodes, not paragraphs.
        XCTAssertEqual(list?["content"]?[0]?["content"]?[0]?["type"], "text")
        XCTAssertEqual(list?["content"]?[2]?["content"]?[0]?["content"]?[0]?["text"], "sub")
    }

    func testTasksAndBulletsBecomeSeparateLists() {
        let doc = ADF.document(fromMarkdown: "- plain\n- [ ] task\n- [X] done\n- plain again")
        XCTAssertEqual(types(doc["content"]), ["bulletList", "taskList", "bulletList"])
        XCTAssertEqual(doc["content"]?[1]?["content"]?[1]?["attrs"]?["state"], "DONE")
    }

    func testOrderedListStartRoundTrip() {
        let doc: JSONValue = ["type": "doc", "version": 1, "content": [[
            "type": "orderedList", "attrs": ["order": 3],
            "content": [
                ["type": "listItem", "content": [["type": "paragraph", "content": [["type": "text", "text": "third"]]]]],
                ["type": "listItem", "content": [["type": "paragraph", "content": [["type": "text", "text": "fourth"]]]]],
            ],
        ]]]
        let (text, parsed) = roundTrip(doc)
        XCTAssertEqual(text, "3. third\n4. fourth")
        XCTAssertEqual(parsed["content"]?[0]?["attrs"]?["order"], 3)
        // Lists starting at 1 carry no attrs.
        XCTAssertNil(ADF.document(fromMarkdown: "1. a\n2. b")["content"]?[0]?["attrs"])
    }

    func testNumberedProseStaysParagraph() {
        let year = ADF.document(fromMarkdown: "2024. Something happened")
        XCTAssertEqual(types(year["content"]), ["paragraph"])
        XCTAssertEqual(year["content"]?[0]?["content"]?[0]?["text"], "2024. Something happened")
        // An ordered item not starting at 1 does not interrupt a paragraph.
        let wrapped = ADF.document(fromMarkdown: "Revenue grew in the\n2. quarter")
        XCTAssertEqual(types(wrapped["content"]), ["paragraph"])
        XCTAssertEqual(types(ADF.document(fromMarkdown: "Steps:\n1. one")["content"]), ["paragraph", "orderedList"])
    }

    // MARK: - Blockquotes

    func testBlockquoteOnlyContainsAllowedChildren() {
        let doc = ADF.document(fromMarkdown: "> # Title `x`\n> text\n> ---\n> > inner\n> - item\n> ```\n> code\n> ```")
        let blocks = doc["content"]?.arrayValue ?? []
        XCTAssertEqual(blocks.count, 1)
        let quote = blocks[0]
        XCTAssertEqual(quote["type"], "blockquote")
        let children = types(quote["content"])
        XCTAssertEqual(children, ["paragraph", "paragraph", "paragraph", "bulletList", "codeBlock"])
        // The heading became a bold paragraph; code text gets no strong mark.
        let heading = quote["content"]?[0]?["content"]
        XCTAssertEqual(heading?[0]?["text"], "Title ")
        XCTAssertEqual(heading?[0]?["marks"]?[0]?["type"], "strong")
        XCTAssertEqual(heading?[1]?["text"], "x")
        XCTAssertEqual(heading?[1]?["marks"]?.arrayValue?.count, 1)
        XCTAssertEqual(quote["content"]?[2]?["content"]?[0]?["text"], "inner")
    }

    func testBlockquoteKeepsTaskSyntaxAsText() {
        let doc = ADF.document(fromMarkdown: "> - [ ] not a task here")
        let quote = doc["content"]?[0]
        XCTAssertEqual(types(quote?["content"]), ["bulletList"])
        XCTAssertEqual(quote?["content"]?[0]?["content"]?[0]?["content"]?[0]?["content"]?[0]?["text"], "[ ] not a task here")
    }

    func testEmptyBlockquoteIsSkipped() {
        XCTAssertEqual(ADF.document(fromMarkdown: "> ---")["content"], [])
        XCTAssertEqual(ADF.document(fromMarkdown: ">")["content"], [])
    }
}
