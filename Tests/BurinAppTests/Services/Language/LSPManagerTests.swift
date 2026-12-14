//
//  LSPManagerTests.swift
//  BurinAppTests
//
//  Tests for LSP integration: config lookup, LSPManager state,
//  LLM tool definitions, context menu builder, LSP types, and position calculation.
//

import XCTest
import AppKit
@testable import BurinApp
@testable import LSPClient
@testable import BurinCore

// MARK: - LanguageRegistry Tests

@MainActor
final class LanguageRegistryTests: XCTestCase {

    func testSwiftLanguageEntry() {
        let entry = LanguageRegistry.shared.language(forExtension: "swift")
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.id, "swift")
        XCTAssertEqual(entry?.displayName, "Swift")
        XCTAssertNotNil(entry?.lspConfig)
        XCTAssertEqual(entry?.lspConfig?.languageId, "swift")
    }

    func testTypescriptLanguageEntry() {
        let entry = LanguageRegistry.shared.language(forExtension: "ts")
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.id, "typescript")
        XCTAssertNotNil(entry?.lspConfig)
    }

    func testDocumentLanguageIdUsesActualDocumentLanguageForRuleEngine() {
        XCTAssertEqual(LSPManager.documentLanguageId(forExtension: "ts"), "typescript")
        XCTAssertEqual(LSPManager.documentLanguageId(forExtension: "tsx"), "typescriptreact")
        XCTAssertEqual(LSPManager.documentLanguageId(forExtension: "js"), "javascript")
        XCTAssertEqual(LSPManager.documentLanguageId(forExtension: "jsx"), "javascriptreact")
    }

    func testJavaScriptUsesOwnEntry() {
        let entry = LanguageRegistry.shared.language(forExtension: "js")
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.id, "javascript")
        XCTAssertNotNil(entry?.lspConfig)
    }

    func testPythonLanguageEntry() {
        let entry = LanguageRegistry.shared.language(forExtension: "py")
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.id, "python")
        XCTAssertNotNil(entry?.lspConfig)
    }

    func testNewLanguagesHaveLSPConfig() {
        // All languages with LSP should have entries
        for ext in ["rs", "go", "c", "cpp", "java", "cs", "kt", "php", "scala", "dart", "ex", "hs", "zig", "rb", "lua"] {
            let entry = LanguageRegistry.shared.language(forExtension: ext)
            XCTAssertNotNil(entry, "Expected language entry for '\(ext)'")
            XCTAssertNotNil(entry?.lspConfig, "Expected LSP config for '\(ext)'")
        }
    }

    func testLanguagesWithoutLSP() {
        for ext in ["md", "txt", "toml", "dockerfile"] {
            let entry = LanguageRegistry.shared.language(forExtension: ext)
            XCTAssertNotNil(entry, "Expected language entry for '\(ext)'")
            XCTAssertNil(entry?.lspConfig, "Expected no LSP config for '\(ext)'")
        }
    }

    func testUnknownExtensionReturnsNil() {
        XCTAssertNil(LanguageRegistry.shared.language(forExtension: ""))
        XCTAssertNil(LanguageRegistry.shared.language(forExtension: "xyz"))
    }

    func testDisplayName() {
        XCTAssertEqual(LanguageRegistry.shared.displayName(forPath: "/foo/bar.swift"), "Swift")
        XCTAssertEqual(LanguageRegistry.shared.displayName(forPath: "/foo/bar.rs"), "Rust")
        XCTAssertEqual(LanguageRegistry.shared.displayName(forPath: "/foo/bar.go"), "Go")
        XCTAssertEqual(LanguageRegistry.shared.displayName(forPath: "/foo/bar.xyz"), "XYZ")
        XCTAssertEqual(LanguageRegistry.shared.displayName(forPath: "/foo/bar"), "Plain Text")
    }

    func testCommentPrefix() {
        XCTAssertEqual(LanguageRegistry.shared.commentPrefix(forExtension: "swift"), "//")
        XCTAssertEqual(LanguageRegistry.shared.commentPrefix(forExtension: "py"), "#")
        XCTAssertEqual(LanguageRegistry.shared.commentPrefix(forExtension: "sql"), "--")
        XCTAssertEqual(LanguageRegistry.shared.commentPrefix(forExtension: "html"), "<!--")
        XCTAssertEqual(LanguageRegistry.shared.commentPrefix(forExtension: "rs"), "//")
        XCTAssertEqual(LanguageRegistry.shared.commentPrefix(forExtension: "go"), "//")
        XCTAssertEqual(LanguageRegistry.shared.commentPrefix(forExtension: "cs"), "//")
        XCTAssertEqual(LanguageRegistry.shared.commentPrefix(forExtension: "kt"), "//")
        XCTAssertEqual(LanguageRegistry.shared.commentPrefix(forExtension: "php"), "//")
        XCTAssertEqual(LanguageRegistry.shared.commentPrefix(forExtension: "scala"), "//")
        XCTAssertEqual(LanguageRegistry.shared.commentPrefix(forExtension: "dart"), "//")
        XCTAssertEqual(LanguageRegistry.shared.commentPrefix(forExtension: "ex"), "#")
        XCTAssertEqual(LanguageRegistry.shared.commentPrefix(forExtension: "hs"), "--")
        XCTAssertEqual(LanguageRegistry.shared.commentPrefix(forExtension: "zig"), "//")
        XCTAssertEqual(LanguageRegistry.shared.commentPrefix(forExtension: "toml"), "#")
        XCTAssertEqual(LanguageRegistry.shared.commentPrefix(forExtension: "dockerfile"), "#")
        XCTAssertEqual(LanguageRegistry.shared.commentPrefix(forExtension: "lua"), "--")
        XCTAssertEqual(LanguageRegistry.shared.commentPrefix(forExtension: "rb"), "#")
    }

    func testFileIcons() {
        XCTAssertEqual(LanguageRegistry.shared.icon(forFileName: "main.swift"), "swift")
        XCTAssertEqual(LanguageRegistry.shared.icon(forFileName: "app.ts"), "t.square")
        XCTAssertEqual(LanguageRegistry.shared.icon(forFileName: "unknown.xyz"), "doc")
    }

    func testFoldDetectors() {
        let registry = LanguageRegistry.shared
        XCTAssertTrue(registry.foldDetectors(forExtension: "swift").contains(.braces))
        XCTAssertTrue(registry.foldDetectors(forExtension: "rs").contains(.braces))
        XCTAssertTrue(registry.foldDetectors(forExtension: "go").contains(.braces))
        XCTAssertTrue(registry.foldDetectors(forExtension: "py").contains(.indentation))
        XCTAssertTrue(registry.foldDetectors(forExtension: "yml").contains(.indentation))
        XCTAssertFalse(registry.foldDetectors(forExtension: "py").contains(.braces))
        XCTAssertFalse(registry.foldDetectors(forExtension: "swift").contains(.indentation))
    }

    func testMarkdownAndPromptFoldDetectors() {
        let registry = LanguageRegistry.shared
        XCTAssertEqual(registry.foldDetectors(forExtension: "md"), .markdownHeadings)
        XCTAssertEqual(
            registry.foldDetectors(forExtension: "harn-prompt"), [.markdownHeadings, .templateDirectives])
    }

    func testImportKeywords() {
        XCTAssertEqual(LanguageRegistry.shared.importKeywords(forExtension: "swift"), ["import "])
        XCTAssertEqual(LanguageRegistry.shared.importKeywords(forExtension: "rs"), ["use "])
        XCTAssertEqual(LanguageRegistry.shared.importKeywords(forExtension: "go"), ["import "])
        XCTAssertEqual(LanguageRegistry.shared.importKeywords(forExtension: "c"), ["#include "])
        XCTAssertNil(LanguageRegistry.shared.importKeywords(forExtension: "txt"))
        XCTAssertEqual(LanguageRegistry.shared.importKeywords(forExtension: "cs"), ["using "])
        XCTAssertEqual(LanguageRegistry.shared.importKeywords(forExtension: "kt"), ["import "])
        XCTAssertEqual(LanguageRegistry.shared.importKeywords(forExtension: "php"), ["use ", "require ", "include "])
        XCTAssertEqual(LanguageRegistry.shared.importKeywords(forExtension: "scala"), ["import "])
        XCTAssertEqual(LanguageRegistry.shared.importKeywords(forExtension: "dart"), ["import "])
        XCTAssertEqual(LanguageRegistry.shared.importKeywords(forExtension: "ex"), ["import ", "use ", "require "])
        XCTAssertEqual(LanguageRegistry.shared.importKeywords(forExtension: "hs"), ["import "])
        XCTAssertEqual(LanguageRegistry.shared.importKeywords(forExtension: "rb"), ["require ", "require_relative "])
    }

    func testAutoDetectLSPServer() {
        // sourcekit-lsp should be findable on macOS with Xcode
        let resolved = LanguageRegistry.shared.resolvedLSPConfig(forExtension: "swift")
        XCTAssertNotNil(resolved, "Expected sourcekit-lsp to be found on this machine")
        XCTAssertEqual(resolved?.languageId, "swift")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: resolved?.executablePath ?? ""))
    }

    func testHashCommentsDetection() {
        XCTAssertTrue(LanguageRegistry.shared.usesHashComments(forExtension: "py"))
        XCTAssertTrue(LanguageRegistry.shared.usesHashComments(forExtension: "sh"))
        XCTAssertTrue(LanguageRegistry.shared.usesHashComments(forExtension: "yml"))
        XCTAssertTrue(LanguageRegistry.shared.usesHashComments(forExtension: "rb"))
        XCTAssertTrue(LanguageRegistry.shared.usesHashComments(forExtension: "ex"))
        XCTAssertTrue(LanguageRegistry.shared.usesHashComments(forExtension: "toml"))
        XCTAssertTrue(LanguageRegistry.shared.usesHashComments(forExtension: "dockerfile"))
        XCTAssertFalse(LanguageRegistry.shared.usesHashComments(forExtension: "swift"))
        XCTAssertFalse(LanguageRegistry.shared.usesHashComments(forExtension: "rs"))
        XCTAssertFalse(LanguageRegistry.shared.usesHashComments(forExtension: "cs"))
        XCTAssertFalse(LanguageRegistry.shared.usesHashComments(forExtension: "kt"))
    }

    // MARK: - New Language Entry Tests

    func testCSharpLanguageEntry() {
        let entry = LanguageRegistry.shared.language(forExtension: "cs")
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.id, "csharp")
        XCTAssertEqual(entry?.displayName, "C#")
        XCTAssertNotNil(entry?.lspConfig)
        XCTAssertEqual(entry?.lspConfig?.languageId, "csharp")
        XCTAssertEqual(entry?.commentPrefix, "//")
        // Also test .csx extension
        let csxEntry = LanguageRegistry.shared.language(forExtension: "csx")
        XCTAssertNotNil(csxEntry)
        XCTAssertEqual(csxEntry?.id, "csharp")
    }

    func testKotlinLanguageEntry() {
        let entry = LanguageRegistry.shared.language(forExtension: "kt")
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.id, "kotlin")
        XCTAssertEqual(entry?.displayName, "Kotlin")
        XCTAssertNotNil(entry?.lspConfig)
        // Also test .kts extension
        let ktsEntry = LanguageRegistry.shared.language(forExtension: "kts")
        XCTAssertNotNil(ktsEntry)
        XCTAssertEqual(ktsEntry?.id, "kotlin")
    }

    func testPHPLanguageEntry() {
        let entry = LanguageRegistry.shared.language(forExtension: "php")
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.id, "php")
        XCTAssertEqual(entry?.displayName, "PHP")
        XCTAssertNotNil(entry?.lspConfig)
        XCTAssertEqual(entry?.lspConfig?.serverName, "PHP Language Server")
    }

    func testScalaLanguageEntry() {
        let entry = LanguageRegistry.shared.language(forExtension: "scala")
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.id, "scala")
        XCTAssertNotNil(entry?.lspConfig)
        // Also test .sc extension
        let scEntry = LanguageRegistry.shared.language(forExtension: "sc")
        XCTAssertNotNil(scEntry)
        XCTAssertEqual(scEntry?.id, "scala")
    }

    func testDartLanguageEntry() {
        let entry = LanguageRegistry.shared.language(forExtension: "dart")
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.id, "dart")
        XCTAssertNotNil(entry?.lspConfig)
        XCTAssertEqual(entry?.lspConfig?.serverName, "Dart Language Server")
    }

    func testElixirLanguageEntry() {
        let entry = LanguageRegistry.shared.language(forExtension: "ex")
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.id, "elixir")
        XCTAssertNotNil(entry?.lspConfig)
        // Also test .exs extension
        let exsEntry = LanguageRegistry.shared.language(forExtension: "exs")
        XCTAssertNotNil(exsEntry)
        XCTAssertEqual(exsEntry?.id, "elixir")
    }

    func testHaskellLanguageEntry() {
        let entry = LanguageRegistry.shared.language(forExtension: "hs")
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.id, "haskell")
        XCTAssertEqual(entry?.commentPrefix, "--")
        XCTAssertNotNil(entry?.lspConfig)
    }

    func testZigLanguageEntry() {
        let entry = LanguageRegistry.shared.language(forExtension: "zig")
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.id, "zig")
        XCTAssertNotNil(entry?.lspConfig)
        XCTAssertEqual(entry?.lspConfig?.serverName, "Zig Language Server")
    }

    func testTOMLLanguageEntry() {
        let entry = LanguageRegistry.shared.language(forExtension: "toml")
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.id, "toml")
        XCTAssertEqual(entry?.commentPrefix, "#")
        XCTAssertNil(entry?.lspConfig)
    }

    func testDockerfileLanguageEntry() {
        let entry = LanguageRegistry.shared.language(forExtension: "dockerfile")
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.id, "dockerfile")
        XCTAssertEqual(entry?.commentPrefix, "#")
        XCTAssertNil(entry?.lspConfig)
    }

    func testUpgradedLanguagesHaveHighlighting() {
        // Ruby, Lua, SQL, and R should have real highlighting (not .plainText)
        for (ext, name) in [("rb", "Ruby"), ("lua", "Lua"), ("sql", "SQL"), ("r", "R")] {
            let lang = LanguageRegistry.shared.language(forExtension: ext)
            XCTAssertNotNil(lang, "\(name) should be registered")
            XCTAssertTrue(MultiLanguageHighlighter.hasHighlighting(for: ext), "\(name) should have syntax highlighting")
        }
    }

    func testAllLSPEnabledLanguagesHaveValidCandidates() {
        for lang in LanguageRegistry.shared.languages {
            guard let lsp = lang.lspConfig else { continue }
            XCTAssertFalse(lsp.candidates.isEmpty, "LSP-enabled language '\(lang.id)' has no candidate paths")
            for candidate in lsp.candidates {
                XCTAssertFalse(candidate.path.isEmpty, "Language '\(lang.id)' has an empty candidate path")
            }
        }
    }

    func testAllRegisteredLanguagesHaveExtensions() {
        for lang in LanguageRegistry.shared.languages {
            XCTAssertFalse(lang.extensions.isEmpty, "Language '\(lang.id)' has no extensions")
        }
    }

    func testRubyNowHasLSP() {
        let entry = LanguageRegistry.shared.language(forExtension: "rb")
        XCTAssertNotNil(entry?.lspConfig, "Ruby should now have LSP config")
        XCTAssertEqual(entry?.lspConfig?.serverName, "Ruby Language Server")
    }

    func testLuaNowHasLSP() {
        let entry = LanguageRegistry.shared.language(forExtension: "lua")
        XCTAssertNotNil(entry?.lspConfig, "Lua should now have LSP config")
        XCTAssertEqual(entry?.lspConfig?.serverName, "Lua Language Server")
    }
}

// MARK: - LSPManager Tests

@MainActor
final class LSPManagerTests: XCTestCase {

    func testLanguageIdForReactExtensions() {
        XCTAssertEqual(LSPManager.languageIdForExtension("tsx"), "typescriptreact")
        XCTAssertEqual(LSPManager.languageIdForExtension("jsx"), "javascriptreact")
    }

    func testLanguageIdForStandardExtensionsFallsBackToDefault() {
        XCTAssertNil(LSPManager.languageIdForExtension("swift"))
        XCTAssertNil(LSPManager.languageIdForExtension("ts"))
        XCTAssertNil(LSPManager.languageIdForExtension("js"))
    }
}

// MARK: - LSPError Tests

@MainActor
final class LSPErrorTests: XCTestCase {

    func testServerErrorDescription() {
        let error = LSPError.serverError("Symbol not found")
        XCTAssertEqual(error.errorDescription, "LSP: Symbol not found")
    }

    func testNotRunningDescription() {
        let error = LSPError.notRunning
        XCTAssertEqual(error.errorDescription, "Language server not running")
    }

    func testTimeoutDescription() {
        let error = LSPError.timeout
        XCTAssertEqual(error.errorDescription, "LSP request timed out")
    }
}

// MARK: - NSTextView.lspPosition(at:) Tests

@MainActor
final class LSPPositionCalculationTests: XCTestCase {

    private func makeTextView(with text: String) -> NSTextView {
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        tv.string = text
        return tv
    }

    func testPositionAtStartOfText() {
        let tv = makeTextView(with: "hello\nworld")
        let pos = tv.lspPosition(at: 0)
        XCTAssertEqual(pos.line, 0)
        XCTAssertEqual(pos.character, 0)
    }

    func testPositionMiddleOfFirstLine() {
        let tv = makeTextView(with: "hello\nworld")
        let pos = tv.lspPosition(at: 3)
        XCTAssertEqual(pos.line, 0)
        XCTAssertEqual(pos.character, 3)
    }

    func testPositionAtNewline() {
        let tv = makeTextView(with: "hello\nworld")
        // Index 5 is the newline character
        let pos = tv.lspPosition(at: 5)
        XCTAssertEqual(pos.line, 0)
        XCTAssertEqual(pos.character, 5)
    }

    func testPositionStartOfSecondLine() {
        let tv = makeTextView(with: "hello\nworld")
        // Index 6 is 'w' on the second line
        let pos = tv.lspPosition(at: 6)
        XCTAssertEqual(pos.line, 1)
        XCTAssertEqual(pos.character, 0)
    }

    func testPositionMiddleOfSecondLine() {
        let tv = makeTextView(with: "hello\nworld")
        // Index 8 is 'r' on the second line
        let pos = tv.lspPosition(at: 8)
        XCTAssertEqual(pos.line, 1)
        XCTAssertEqual(pos.character, 2)
    }

    func testPositionAtEndOfText() {
        let tv = makeTextView(with: "hello\nworld")
        // charIndex past all characters falls through to end
        let pos = tv.lspPosition(at: 11)
        XCTAssertEqual(pos.line, 1)
        XCTAssertEqual(pos.character, 5)
    }

    func testPositionWithMultipleLines() {
        let tv = makeTextView(with: "line1\nline2\nline3")
        // 'l' of line3 is at index 12
        let pos = tv.lspPosition(at: 12)
        XCTAssertEqual(pos.line, 2)
        XCTAssertEqual(pos.character, 0)
    }

    func testPositionWithEmptyText() {
        let tv = makeTextView(with: "")
        let pos = tv.lspPosition(at: 0)
        XCTAssertEqual(pos.line, 0)
        XCTAssertEqual(pos.character, 0)
    }

    func testPositionWithEmptyLines() {
        let tv = makeTextView(with: "a\n\nb")
        // Index 2 is the second newline (empty line)
        let pos2 = tv.lspPosition(at: 2)
        XCTAssertEqual(pos2.line, 1)
        XCTAssertEqual(pos2.character, 0)

        // Index 3 is 'b' on line 2
        let pos3 = tv.lspPosition(at: 3)
        XCTAssertEqual(pos3.line, 2)
        XCTAssertEqual(pos3.character, 0)
    }

    func testPositionSingleLineNoNewline() {
        let tv = makeTextView(with: "abcdef")
        let pos = tv.lspPosition(at: 4)
        XCTAssertEqual(pos.line, 0)
        XCTAssertEqual(pos.character, 4)
    }
}
