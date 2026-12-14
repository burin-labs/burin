import XCTest
@testable import BurinApp
import BurinCore
import LSPClient
import AcceptanceSupport

@MainActor
final class GhostTextContextTests: XCTestCase {

    private var service: GhostTextService!

    override func setUp() async throws {
        try await super.setUp()
        service = GhostTextService()
    }

    override func tearDown() async throws {
        service = nil
        try await super.tearDown()
    }

    // MARK: - Import Extraction

    func testImportsExtractedFromFirst30Lines() {
        var lines = [String]()
        lines.append("import Foundation")
        lines.append("import SwiftUI")
        lines.append("")
        // Pad to 35 lines total so imports are within the first 30
        for i in 3..<35 {
            lines.append("// line \(i)")
        }
        // Add an import after line 30 — should NOT appear
        lines[32] = "import ShouldNotAppear"
        let content = lines.joined(separator: "\n")
        // Place cursor around line 15
        let cursorOffset = lines.prefix(15).joined(separator: "\n").count

        let context = service.buildContextForGhostText(
            content: content,
            cursorOffset: cursorOffset,
            filePath: "/tmp/test.swift",
            language: "swift"
        )

        XCTAssertTrue(context.contains("import Foundation"), "Should include Foundation import")
        XCTAssertTrue(context.contains("import SwiftUI"), "Should include SwiftUI import")
        XCTAssertFalse(context.contains("ShouldNotAppear"), "Should not include imports beyond line 30")
    }

    // MARK: - Enclosing Scope Detection

    func testEnclosingScopeFound() {
        let content = """
        import Foundation

        class MyClass {
            func doSomething() {
                let x = 1
                // cursor here
            }
        }
        """
        let lines = content.components(separatedBy: "\n")
        // Cursor at "// cursor here" line (line 5, 0-indexed)
        let cursorOffset = lines.prefix(5).joined(separator: "\n").count + 5

        let context = service.buildContextForGhostText(
            content: content,
            cursorOffset: cursorOffset,
            filePath: "/tmp/test.swift",
            language: "swift"
        )

        XCTAssertTrue(context.contains("func doSomething()"), "Should find enclosing function")
    }

    func testEnclosingScopeFindsClass() {
        let content = """
        class MyService {
            // cursor line
        }
        """
        // Cursor on line 1
        let cursorOffset = "class MyService {\n".count + 2

        let context = service.buildContextForGhostText(
            content: content,
            cursorOffset: cursorOffset,
            filePath: "/tmp/test.swift",
            language: "swift"
        )

        XCTAssertTrue(context.contains("class MyService"), "Should find enclosing class")
    }

    func testEnclosingScopeForPython() {
        let content = """
        class Handler:
            def process(self, data):
                result = transform(data)
                # cursor
        """
        let lines = content.components(separatedBy: "\n")
        let cursorOffset = lines.prefix(3).joined(separator: "\n").count + 5

        let context = service.buildContextForGhostText(
            content: content,
            cursorOffset: cursorOffset,
            filePath: "/tmp/handler.py",
            language: "python"
        )

        XCTAssertTrue(context.contains("def process(self, data):"), "Should find enclosing Python def")
    }

    func testNearbySymbolContextIncluded() {
        let content = """
        import Foundation

        struct User {
            let id: String
        }

        func renderUser(_ user: User) -> String {
            return user.
        }
        """

        let context = service.buildContextForGhostText(
            content: content,
            cursorOffset: content.count,
            filePath: "/tmp/User.swift",
            language: "swift"
        )

        XCTAssertTrue(context.contains("Nearby symbols:"))
        XCTAssertTrue(context.contains("struct User"))
        XCTAssertTrue(context.contains("func renderUser"))
    }

    // MARK: - Context Window

    func testContextWindow20Before5After() {
        var lines = [String]()
        for i in 0..<50 {
            lines.append("marker_\(String(format: "%03d", i))")
        }
        let content = lines.joined(separator: "\n")
        // Cursor at start of line 30 (add 1 for the newline after line 29)
        let cursorOffset = lines.prefix(30).joined(separator: "\n").count + 1

        let context = service.buildContextForGhostText(
            content: content,
            cursorOffset: cursorOffset,
            filePath: "/tmp/test.swift",
            language: "swift"
        )

        // Should include line 10 (30 - 20) but not line 9
        XCTAssertTrue(context.contains("marker_010"), "Should include 20 lines before cursor")
        XCTAssertFalse(context.contains("marker_009"), "Should not include lines beyond 20 before cursor")

        // Should include line 34 (30 + 4) but not line 35 (30 + 5)
        XCTAssertTrue(context.contains("marker_034"), "Should include up to 5 lines after cursor")
        XCTAssertFalse(context.contains("marker_035"), "Should not include lines beyond 5 after cursor")
    }

    // MARK: - Edge Cases

    func testCursorAtBeginningOfFile() {
        let content = """
        import Foundation

        func hello() {
            print("hi")
        }
        """
        let cursorOffset = 0

        let context = service.buildContextForGhostText(
            content: content,
            cursorOffset: cursorOffset,
            filePath: "/tmp/test.swift",
            language: "swift"
        )

        // Should not crash, should include at least some content
        XCTAssertTrue(context.contains("Language: swift"))
        XCTAssertTrue(context.contains("import Foundation"))
    }

    func testCursorAtEndOfFile() {
        let content = """
        import Foundation

        func hello() {
            print("hi")
        }
        """
        let cursorOffset = content.count

        let context = service.buildContextForGhostText(
            content: content,
            cursorOffset: cursorOffset,
            filePath: "/tmp/test.swift",
            language: "swift"
        )

        // Should not crash
        XCTAssertTrue(context.contains("Language: swift"))
        XCTAssertTrue(context.contains("func hello()"))
    }

    func testEmptyFile() {
        let content = ""
        let cursorOffset = 0

        let context = service.buildContextForGhostText(
            content: content,
            cursorOffset: cursorOffset,
            filePath: "/tmp/empty.swift",
            language: "swift"
        )

        // Should not crash, should contain language info
        XCTAssertTrue(context.contains("Language: swift"))
        XCTAssertTrue(context.contains("File: empty.swift"))
    }

    // MARK: - Language and File Info

    func testLanguageAndFileInfoIncluded() {
        let content = "const x = 1;\n"
        let cursorOffset = content.count

        let context = service.buildContextForGhostText(
            content: content,
            cursorOffset: cursorOffset,
            filePath: "/Users/dev/project/src/utils.ts",
            language: "typescript"
        )

        XCTAssertTrue(context.contains("Language: typescript"))
        XCTAssertTrue(context.contains("File: utils.ts"))
    }

    // MARK: - Provider Selection

    /// Build a throwaway UserDefaults suite per test so parallel test runs
    /// can't race on shared `.standard` keys. The suite is wiped on
    /// teardown so nothing leaks between runs.
    private func makeIsolatedDefaults(
        function: String = #function
    ) -> (defaults: UserDefaults, teardown: () -> Void) {
        let suite = "burin.ghostText.tests.\(function).\(UUID().uuidString)"
        let defaults = TestUserDefaults.suite(suite)!
        let teardown = { UserDefaults().removePersistentDomain(forName: suite) }
        return (defaults, teardown)
    }

    func testProviderSelectionWithAnthropicKeyOnly() {
        let (defaults, teardown) = makeIsolatedDefaults()
        defer { teardown() }
        defaults.set(LLMProviderType.anthropic.rawValue, forKey: CompletionModelSettings.providerDefaultsKey)
        defaults.set("claude-haiku-4-5-20251001", forKey: CompletionModelSettings.modelDefaultsKey)

        let secrets = SecretsManager.shared
        if secrets.hasAnthropicKey {
            let provider = selectGhostTextProvider(defaults: defaults)
            XCTAssertNotNil(provider, "Should return provider when API key is available")
            XCTAssertTrue(provider is HarnGhostTextProvider)
        }
    }

    func testProviderSelectionRespectsExplicitPreference() {
        let (defaults, teardown) = makeIsolatedDefaults()
        defer { teardown() }
        defaults.set(LLMProviderType.ollama.rawValue, forKey: CompletionModelSettings.providerDefaultsKey)
        defaults.set(CompletionModelSettings.defaultModel, forKey: CompletionModelSettings.modelDefaultsKey)
        defaults.set(true, forKey: "burin_ollamaAvailable")

        let provider = selectGhostTextProvider(defaults: defaults)
        XCTAssertNotNil(provider, "selectGhostTextProvider() returned nil despite burin_ollamaAvailable=true")
        XCTAssertTrue(provider is HarnGhostTextProvider)
    }

    func testProviderSelectionUsesProjectRootWhenProvided() throws {
        let (defaults, teardown) = makeIsolatedDefaults()
        defer { teardown() }
        defaults.set(LLMProviderType.ollama.rawValue, forKey: CompletionModelSettings.providerDefaultsKey)
        defaults.set(CompletionModelSettings.defaultModel, forKey: CompletionModelSettings.modelDefaultsKey)

        let provider = try XCTUnwrap(
            selectGhostTextProvider(defaults: defaults, projectRoot: "/tmp/project") as? HarnGhostTextProvider
        )

        XCTAssertEqual(provider.projectRoot, "/tmp/project")
    }

    func testCompletionModelSettingsDefaultToLocalOllamaRoute() {
        let (defaults, teardown) = makeIsolatedDefaults()
        defer { teardown() }

        let route = CompletionModelSettings.route(defaults: defaults)

        XCTAssertEqual(route.provider, .ollama)
        XCTAssertEqual(route.modelID, CompletionModelSettings.defaultModel)
    }

    func testCompletionModelSettingsDisabledLanguagesAreNormalized() {
        let (defaults, teardown) = makeIsolatedDefaults()
        defer { teardown() }
        CompletionModelSettings.saveDisabledLanguagesText(" Swift, markdown\nJSON ", defaults: defaults)

        XCTAssertFalse(CompletionModelSettings.isEnabled(for: "swift", defaults: defaults))
        XCTAssertFalse(CompletionModelSettings.isEnabled(for: "JSON", defaults: defaults))
        XCTAssertTrue(CompletionModelSettings.isEnabled(for: "typescript", defaults: defaults))
    }

    // MARK: - Debounce Behavior

    func testCancelClearsPendingWork() {
        let (defaults, teardown) = makeIsolatedDefaults()
        defer { teardown() }
        CompletionModelSettings.saveDisabledLanguagesText("swift", defaults: defaults)
        service = GhostTextService(defaults: defaults)

        service.cancel()
        // After cancel, requesting and then immediately cancelling should not crash
        var completionCalled = false
        service.requestCompletion(
            content: "let x = ",
            cursorPosition: 8,
            filePath: "/tmp/test.swift",
            projectRoot: nil
        ) { _ in
            completionCalled = true
        }
        // Cancel immediately — simulating rapid typing.
        service.cancel()
        // `swift` is disabled here, so requestCompletion resolves synchronously
        // to a nil suggestion: there is no debounced async work to wait for.
        // Assert that invariant directly instead of sleeping on a settle timer
        // (the old 0.5s asyncAfter was pure dead time and asserted nothing).
        XCTAssertTrue(
            completionCalled,
            "a disabled-language request resolves synchronously without crashing"
        )
    }

    // MARK: - Prefix/Suffix Building

    func testPrefixSuffixBuilding() {
        let content = """
        import Foundation

        func hello() {
            let x = 42
            print(x)
        }
        """
        // Cursor at end of "let x = 42"
        let lines = content.components(separatedBy: "\n")
        let cursorOffset = lines.prefix(4).joined(separator: "\n").count

        let (prefix, suffix) = service.buildPrefixSuffix(content: content, cursorPosition: cursorOffset)

        XCTAssertTrue(prefix.contains("func hello()"), "Prefix should contain lines before cursor")
        XCTAssertTrue(suffix.contains("print(x)"), "Suffix should contain lines after cursor")
    }

    func testPrefixSuffixUsesAppKitUTF16Offsets() {
        let line = "let face = \"😀\""
        let content = "\(line)\nprint(face)"
        let cursorOffset = (line as NSString).length

        let (prefix, suffix) = service.buildPrefixSuffix(content: content, cursorPosition: cursorOffset)

        XCTAssertTrue(prefix.contains("😀"), "Prefix should preserve composed characters before the cursor")
        XCTAssertTrue(suffix.contains("print(face)"), "Suffix should start after the UTF-16 cursor offset")
    }

    func testContextBuilderUsesAppKitUTF16Offsets() {
        let content = """
        import Foundation
        let face = "😀"
        print(face)
        """
        let cursorOffset = ("import Foundation\nlet face = \"😀\"" as NSString).length

        let context = service.buildContextForGhostText(
            content: content,
            cursorOffset: cursorOffset,
            filePath: "/tmp/Emoji.swift",
            language: "swift"
        )

        XCTAssertTrue(context.contains("let face"))
        XCTAssertTrue(context.contains("print(face)"))
    }

    // MARK: - Should Show Ghost Text

    func testShouldShowAtEndOfLine() {
        let content = "let x = 1\nlet y = 2"
        // Cursor at end of first line (position 9, before \n)
        XCTAssertTrue(service.shouldShowGhostText(content: content, cursorPosition: 9))
    }

    func testShouldShowAtEndOfFile() {
        let content = "let x = 1"
        XCTAssertTrue(service.shouldShowGhostText(content: content, cursorPosition: content.count))
    }

    func testShouldNotShowMidToken() {
        let content = "completionHandler"
        // Cursor in the middle of the word (between 'n' and 'H')
        XCTAssertFalse(service.shouldShowGhostText(content: content, cursorPosition: 10))
    }

    func testShouldShowAfterSpace() {
        let content = "let x = "
        XCTAssertTrue(service.shouldShowGhostText(content: content, cursorPosition: content.count))
    }

    func testShouldShowAfterOpenParen() {
        let content = "print("
        XCTAssertTrue(service.shouldShowGhostText(content: content, cursorPosition: content.count))
    }

    func testShouldShowAtEndOfLineWithAppKitUTF16Offset() {
        let line = "let face = \"😀\""
        let content = "\(line)\nlet next = face"
        let cursorOffset = (line as NSString).length

        XCTAssertTrue(service.shouldShowGhostText(content: content, cursorPosition: cursorOffset))
    }
}

// FuzzyMatcher tests moved to FuzzyMatcherTests.swift
