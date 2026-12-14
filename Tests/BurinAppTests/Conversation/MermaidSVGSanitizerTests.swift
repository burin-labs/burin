//
//  MermaidSVGSanitizerTests.swift
//  BurinAppTests
//
//  F24: SVG returned from the Mermaid WebView and placed on the
//  pasteboard must have <script> blocks, on*= handlers, and
//  javascript:/data:/vbscript: hrefs scrubbed first.
//

import XCTest
@testable import BurinApp

final class MermaidSVGSanitizerTests: XCTestCase {

    func testStripsScriptTags() {
        let dirty = "<svg><script>alert(1)</script><g/></svg>"
        let clean = MermaidSVGSanitizer.sanitize(dirty)
        XCTAssertFalse(clean.lowercased().contains("<script"))
        XCTAssertFalse(clean.contains("alert"))
    }

    func testStripsSelfClosingScriptTag() {
        let dirty = "<svg><script src=\"evil.js\" /></svg>"
        let clean = MermaidSVGSanitizer.sanitize(dirty)
        XCTAssertFalse(clean.lowercased().contains("<script"))
    }

    func testStripsOnClickHandler() {
        let dirty = "<svg><rect onclick=\"alert(1)\" /></svg>"
        let clean = MermaidSVGSanitizer.sanitize(dirty)
        XCTAssertFalse(clean.contains("onclick"))
    }

    func testStripsOnLoadHandlerSingleQuoted() {
        let dirty = "<svg onload='alert(1)'><g/></svg>"
        let clean = MermaidSVGSanitizer.sanitize(dirty)
        XCTAssertFalse(clean.lowercased().contains("onload"))
    }

    func testStripsJavascriptHref() {
        let dirty = "<svg><a href=\"javascript:alert(1)\">x</a></svg>"
        let clean = MermaidSVGSanitizer.sanitize(dirty)
        XCTAssertFalse(clean.lowercased().contains("javascript:"))
    }

    func testStripsXlinkHrefJavascript() {
        let dirty = "<svg><a xlink:href='javascript:alert(1)'>x</a></svg>"
        let clean = MermaidSVGSanitizer.sanitize(dirty)
        XCTAssertFalse(clean.lowercased().contains("javascript:"))
    }

    func testStripsDataURIHref() {
        let dirty = "<svg><a href=\"data:text/html,<script>\">x</a></svg>"
        let clean = MermaidSVGSanitizer.sanitize(dirty)
        XCTAssertFalse(clean.lowercased().contains("data:"))
    }

    func testKeepsSafeHttpsHref() {
        let dirty = "<svg><a href=\"https://example.com\">x</a></svg>"
        let clean = MermaidSVGSanitizer.sanitize(dirty)
        XCTAssertTrue(clean.contains("https://example.com"))
    }

    func testStripsMultipleOnHandlers() {
        let dirty = "<svg onmouseover=\"x()\" onclick=\"y()\" onload=\"z()\"><g/></svg>"
        let clean = MermaidSVGSanitizer.sanitize(dirty)
        XCTAssertFalse(clean.lowercased().contains("onmouseover"))
        XCTAssertFalse(clean.lowercased().contains("onclick"))
        XCTAssertFalse(clean.lowercased().contains("onload"))
    }
}
