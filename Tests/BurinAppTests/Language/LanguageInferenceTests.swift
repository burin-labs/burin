import XCTest
@testable import BurinApp

@MainActor
final class LanguageInferenceTests: XCTestCase {

    // MARK: - Extension-based Detection (via ProjectStateManager)

    func testSwiftExtension() {
        let lang = ProjectStateManager.shared.effectiveLanguageId(forPath: "/path/to/file.swift")
        XCTAssertEqual(lang, "swift")
    }

    func testTypeScriptExtension() {
        let ts = ProjectStateManager.shared.effectiveLanguageId(forPath: "app.ts")
        XCTAssertTrue(ts == "typescript" || ts == "typescriptreact")
        let tsx = ProjectStateManager.shared.effectiveLanguageId(forPath: "app.tsx")
        XCTAssertTrue(tsx == "typescript" || tsx == "typescriptreact")
    }

    func testJavaScriptExtension() {
        let js = ProjectStateManager.shared.effectiveLanguageId(forPath: "app.js")
        XCTAssertTrue(js == "javascript" || js == "javascriptreact")
        let jsx = ProjectStateManager.shared.effectiveLanguageId(forPath: "app.jsx")
        XCTAssertTrue(jsx == "javascript" || jsx == "javascriptreact")
    }

    func testPythonExtension() {
        XCTAssertEqual(ProjectStateManager.shared.effectiveLanguageId(forPath: "script.py"), "python")
    }

    func testRustExtension() {
        XCTAssertEqual(ProjectStateManager.shared.effectiveLanguageId(forPath: "main.rs"), "rust")
    }

    func testGoExtension() {
        XCTAssertEqual(ProjectStateManager.shared.effectiveLanguageId(forPath: "main.go"), "go")
    }

    func testCSSExtension() {
        XCTAssertEqual(ProjectStateManager.shared.effectiveLanguageId(forPath: "styles.css"), "css")
    }

    func testHTMLExtension() {
        XCTAssertEqual(ProjectStateManager.shared.effectiveLanguageId(forPath: "index.html"), "html")
    }

    func testJSONExtension() {
        XCTAssertEqual(ProjectStateManager.shared.effectiveLanguageId(forPath: "config.json"), "json")
    }

    func testUnknownExtension() {
        let lang = ProjectStateManager.shared.effectiveLanguageId(forPath: "file.xyz123")
        XCTAssertEqual(lang, "plaintext")
    }

    // MARK: - Content-based Detection

    func testDetectSwiftFromContent() {
        let content = "import SwiftUI\nstruct MyView: View {\n    var body: some View { Text(\"hello\") }\n}"
        let lang = LanguageInference.detectFromContent(content)
        XCTAssertEqual(lang, "swift")
    }

    func testDetectPythonFromShebang() {
        let content = "#!/usr/bin/env python3\nprint('hello')\n"
        let lang = LanguageInference.detectFromContent(content)
        XCTAssertEqual(lang, "python")
    }

    func testDetectShellFromShebang() {
        let content = "#!/bin/bash\necho hello\n"
        let lang = LanguageInference.detectFromContent(content)
        XCTAssertEqual(lang, "shell")
    }

    func testDetectEmptyContent() {
        let lang = LanguageInference.detectFromContent("")
        XCTAssertNil(lang)
    }
}
