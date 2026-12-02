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
}
