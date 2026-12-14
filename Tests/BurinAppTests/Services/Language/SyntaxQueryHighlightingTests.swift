import XCTest
@testable import BurinApp

/// The grammar-query highlighter: every bundled grammar's queries load and
/// compile, the editor's windowed and incremental paths agree with a fresh
/// full parse, and query precedence picks the specific capture.
final class SyntaxQueryHighlightingTests: XCTestCase {
    func testEveryGrammarLoadsAndCompilesItsHighlightQuery() {
        for language in TreeSitterLanguage.allCases {
            let configuration = SyntaxGrammar.configuration(for: language)
            XCTAssertNotNil(configuration?.queries[.highlights], "highlights for \(language.rawValue)")
        }
    }

    func testLaterPatternWinsForTheSameNode() {
        // JavaScript's query captures every identifier as @variable first and
        // a declared function's name as @function later.
        let tokens = MultiLanguageHighlighter().highlightCode("function greet() {}", language: "js")
        XCTAssertEqual(tokens.first { $0.0 == "greet" }?.1, .function)
    }

    func testInheritedQueriesApplyToTheDerivedLanguage() {
        // TypeScript layers its own query over JavaScript's; both must apply.
        let tokens = MultiLanguageHighlighter().highlightCode("function f(x: Promise<string>) {}", language: "ts")
        XCTAssertEqual(tokens.first { $0.0 == "function" }?.1, .keyword)
        XCTAssertEqual(tokens.first { $0.0 == "Promise" }?.1, .type)
    }

    func testWindowedSpansMatchTheFullDocument() {
        let code = """
        struct Point {
            let x: Int // horizontal
            let label = "a \\(x) b"
        }
        """
        let length = (code as NSString).length
        let full = MultiLanguageHighlighter().spans(for: code, language: "swift", in: NSRange(location: 0, length: length))
        XCTAssertFalse(full.isEmpty)
        let window = NSRange(location: 20, length: 30)
        let windowed = MultiLanguageHighlighter().spans(for: code, language: "swift", in: window)
        let expected = full.compactMap { span -> SyntaxSpan? in
            let clipped = NSIntersectionRange(span.range, window)
            return clipped.length > 0 ? SyntaxSpan(range: clipped, token: span.token) : nil
        }
        XCTAssertEqual(windowed, expected)
    }

    func testIncrementalEditsMatchAFreshParse() {
        let highlighter = MultiLanguageHighlighter()
        var code = "fn main() {\n    let x = 1;\n}\n"
        _ = highlighter.highlightCode(code, language: "rs")
        for edit in ["\"open string", "\"; // closed", "\n/* block", " */ fn other() {}"] {
            code.insert(contentsOf: edit, at: code.index(code.startIndex, offsetBy: 15))
            let incremental = highlighter.highlightCode(code, language: "rs")
            let fresh = MultiLanguageHighlighter().highlightCode(code, language: "rs")
            XCTAssertEqual(incremental.map(\.0), fresh.map(\.0), "after inserting \(edit)")
            XCTAssertEqual(incremental.map(\.1), fresh.map(\.1), "after inserting \(edit)")
        }
    }

    func testLuaMatchPredicateFiltersCaptures() {
        // Zig's query marks an identifier a type only when it is capitalized.
        let tokens = MultiLanguageHighlighter().highlightCode("const lower = Upper;", language: "zig")
        XCTAssertNotEqual(tokens.first { $0.0 == "lower" }?.1, .type)
        XCTAssertEqual(tokens.first { $0.0 == "Upper" }?.1, .type)
    }

    /// The registry and the grammar table list extensions separately; an entry
    /// the grammar table misses would silently render uncolored.
    func testEveryRegisteredLanguageHasHighlighting() {
        for entry in LanguageRegistry.buildLanguageList() where entry.id != "plaintext" {
            XCTAssertTrue(MultiLanguageHighlighter.hasHighlighting(for: entry.id), entry.id)
            for ext in entry.extensions {
                XCTAssertTrue(MultiLanguageHighlighter.hasHighlighting(for: ext), "\(entry.id) .\(ext)")
            }
        }
    }

    /// A query that compiles can still name nodes this parser never produces,
    /// which leaves the language uncolored.
    private struct Sample {
        let language: String
        let code: String
        let token: String
        let role: TokenType

        init(_ language: String, _ code: String, _ token: String, _ role: TokenType) {
            self.language = language
            self.code = code
            self.token = token
            self.role = role
        }
    }

    func testEachGrammarColorsARepresentativeToken() {
        let samples: [Sample] = [
            Sample("json", #"{"name": "v", "ok": true}"#, #""name""#, .keyword),
            Sample("json", #"{"name": "v", "ok": true}"#, #""v""#, .string),
            Sample("json", #"{"name": "v", "ok": true}"#, "true", .constant),
            Sample("yaml", "name: value\ncount: 3\n", "name", .keyword),
            Sample("yaml", "name: value\ncount: 3\n", "3", .number),
            Sample("toml", "[server]\nport = 8080\n", "8080", .number),
            Sample("css", ".main { color: red; }", "color", .type),
            Sample("css", ".main { color: red; }", "red", .constant),
            Sample("scss", ".a { margin: 4px; }", "4", .number),
            Sample("html", "<div class=\"a\">hi</div>", "div", .keyword),
            Sample("xml", "<root attr=\"v\"/>", "root", .keyword),
            Sample("md", "# Title\n\nSome `code` here.\n", "Title", .keyword),
            Sample("md", "# Title\n\nSome `code` here.\n", "#", .keyword),
            Sample("md", "- one **bold** and *slant*\n", "- ", .keyword),
            Sample("md", "- one **bold** and *slant*\n", "bold", .keyword),
            Sample("md", "- one **bold** and *slant*\n", "slant", .type),
            Sample("sql", "SELECT id FROM users;", "SELECT", .keyword),
            Sample("dockerfile", "FROM alpine\nRUN echo hi\n", "FROM", .keyword),
            Sample("graphql", "query Q { user { id } }", "query", .keyword),
            Sample("proto", "syntax = \"proto3\";\nmessage M { int32 id = 1; }", "message", .keyword),
            Sample("tf", "resource \"aws_s3_bucket\" \"b\" {\n  count = 2\n}\n", "2", .number),
            Sample("dart", "void main() { final x = 1; }", "final", .keyword)
        ]
        let highlighter = MultiLanguageHighlighter()
        for sample in samples {
            let tokens = highlighter.highlightCode(sample.code, language: sample.language)
            XCTAssertEqual(tokens.map(\.0).joined(), sample.code, sample.language)
            XCTAssertEqual(tokens.first { $0.0 == sample.token }?.1, sample.role, "\(sample.language): \(sample.token)")
        }
    }

    func testMarkdownFencesAndFrontMatterInjectTheirLanguage() {
        let code = """
        ---
        title: Notes
        ---

        ```swift
        func greet() {}
        ```
        """
        let tokens = MultiLanguageHighlighter().highlightCode(code, language: "md")
        XCTAssertEqual(tokens.first { $0.0 == "func" }?.1, .keyword)
        XCTAssertEqual(tokens.first { $0.0 == "Notes" }?.1, .string)
    }

    func testCaptureNamesFallBackToTheirGeneralRole() {
        XCTAssertEqual(TokenType(captureName: "function.method.call"), .function)
        XCTAssertEqual(TokenType(captureName: "keyword.control.return"), .keyword)
        XCTAssertEqual(TokenType(captureName: "variable.builtin"), .keyword)
        XCTAssertEqual(TokenType(captureName: "variable.parameter"), .variable)
        XCTAssertNil(TokenType(captureName: "spell"))
    }
}
