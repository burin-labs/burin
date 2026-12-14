//
//  MarkdownPreviewSecurityTests.swift
//  BurinAppTests
//
//  F6: markdown preview URL allowlist. The renderer must reject
//  javascript:, data:, and vbscript: href / src values from agent-
//  generated or untrusted markdown.
//

import XCTest
@testable import BurinApp

@MainActor
final class MarkdownPreviewSecurityTests: XCTestCase {

    // MARK: - sanitizedHref allowlist

    func testHTTPSHrefIsAllowed() {
        XCTAssertNotNil(MarkdownPreviewView.sanitizedHref("https://example.com/x"))
    }

    func testHTTPHrefIsAllowed() {
        XCTAssertNotNil(MarkdownPreviewView.sanitizedHref("http://example.com/x"))
    }

    func testMailtoHrefIsAllowed() {
        XCTAssertNotNil(MarkdownPreviewView.sanitizedHref("mailto:hi@example.com"))
    }

    func testFileHrefIsAllowed() {
        XCTAssertNotNil(MarkdownPreviewView.sanitizedHref("file:///tmp/x"))
    }

    func testRelativeHrefIsAllowed() {
        XCTAssertNotNil(MarkdownPreviewView.sanitizedHref("foo/bar.png"))
        XCTAssertNotNil(MarkdownPreviewView.sanitizedHref("./image.svg"))
        XCTAssertNotNil(MarkdownPreviewView.sanitizedHref("../up.png"))
        XCTAssertNotNil(MarkdownPreviewView.sanitizedHref("/abs/path"))
        XCTAssertNotNil(MarkdownPreviewView.sanitizedHref("#fragment"))
    }

    func testJavascriptHrefIsRejected() {
        XCTAssertNil(MarkdownPreviewView.sanitizedHref("javascript:alert(1)"))
        XCTAssertNil(MarkdownPreviewView.sanitizedHref("JAVASCRIPT:alert(1)"))
        XCTAssertNil(MarkdownPreviewView.sanitizedHref(" javascript:alert(1)"))
    }

    func testDataHrefIsRejected() {
        XCTAssertNil(MarkdownPreviewView.sanitizedHref("data:text/html,<script>alert(1)</script>"))
        XCTAssertNil(MarkdownPreviewView.sanitizedHref("DATA:text/html,<script>"))
    }

    func testVbscriptHrefIsRejected() {
        XCTAssertNil(MarkdownPreviewView.sanitizedHref("vbscript:msgbox(1)"))
    }

    func testFtpAndOtherSchemesAreRejected() {
        XCTAssertNil(MarkdownPreviewView.sanitizedHref("ftp://example.com/x"))
        XCTAssertNil(MarkdownPreviewView.sanitizedHref("telnet://host"))
    }

    func testControlCharsAreRejected() {
        XCTAssertNil(MarkdownPreviewView.sanitizedHref("https://example.com/\n/x"))
        XCTAssertNil(MarkdownPreviewView.sanitizedHref("javascript\u{0}:alert(1)"))
    }

    // MARK: - inlineMarkdown end-to-end

    func testInlineMarkdownStripsJavascriptLink() {
        let rendered = MarkdownParser.inlineMarkdown("[click](javascript:alert(1))")
        XCTAssertFalse(rendered.lowercased().contains("javascript:"))
        // The visible label should survive.
        XCTAssertTrue(rendered.contains("click"))
        XCTAssertFalse(rendered.contains("<a"))
    }

    func testInlineMarkdownKeepsHttpsLink() {
        let rendered = MarkdownParser.inlineMarkdown("[burin](https://burin.dev)")
        XCTAssertTrue(rendered.contains("<a href=\"https://burin.dev\">burin</a>"))
    }

    func testInlineMarkdownStripsDataImage() {
        let rendered = MarkdownParser.inlineMarkdown("![pwn](data:text/html,<script>)")
        XCTAssertFalse(rendered.lowercased().contains("data:"))
        XCTAssertFalse(rendered.contains("<img"))
    }
}
