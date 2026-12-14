import XCTest
@testable import BurinApp

/// Compound file suffixes (`plan.harn.prompt`) must resolve to the longest
/// registered suffix, not to the bare path extension.
@MainActor
final class LanguageSuffixResolutionTests: XCTestCase {
    private let registry = LanguageRegistry.shared

    func testCompoundSuffixBeatsBareExtension() {
        XCTAssertEqual(registry.language(forFileName: "plan-system.harn.prompt")?.id, "harn-prompt")
        XCTAssertEqual(registry.language(forFileName: "notes.prompt")?.id, "harn-prompt")
        XCTAssertEqual(registry.language(forFileName: "pipeline.harn")?.id, "harn")
    }

    func testResolutionIsCaseInsensitiveAndPathAware() {
        XCTAssertEqual(registry.language(forPath: "/a/b/Plan.HARN.Prompt")?.id, "harn-prompt")
        XCTAssertEqual(registry.language(forPath: "/a/b/main.swift")?.id, "swift")
    }

    func testUnknownAndExtensionlessNamesResolveToNothing() {
        XCTAssertNil(registry.language(forFileName: "Makefile"))
        XCTAssertNil(registry.language(forFileName: "archive.unknownext"))
    }

    func testDisplayNameAndIconFollowTheCompoundSuffix() {
        XCTAssertEqual(registry.displayName(forPath: "/a/plan.harn.prompt"), "Harn Prompt")
        XCTAssertEqual(registry.icon(forFileName: "plan.harn.prompt"), "wand.and.stars")
        XCTAssertEqual(registry.icon(forFileName: "pipeline.harn"), "wand.and.stars")
        XCTAssertEqual(registry.displayName(forPath: "/a/bar.xyz"), "XYZ")
        XCTAssertEqual(registry.displayName(forPath: "/a/bar"), "Plain Text")
    }

    func testEffectiveLanguageIdRoutesThroughTheRegistry() {
        let state = ProjectStateManager.shared
        XCTAssertEqual(state.effectiveLanguageId(forPath: "/a/plan-system.harn.prompt"), "harn-prompt")
        XCTAssertEqual(state.effectiveLanguageId(forPath: "/a/agenda.harn"), "harn")
        XCTAssertEqual(state.effectiveLanguageId(forPath: "/a/README.md"), "markdown")
    }

    /// The bundled harn-lsp cannot parse prompt templates yet, so prompt files
    /// must not be routed to it.
    func testPromptFilesAreNotSentToTheHarnLanguageServer() {
        XCTAssertNil(registry.language(forFileName: "plan.harn.prompt")?.lspConfig)
        XCTAssertFalse(registry.lspExtensions.contains("prompt"))
        XCTAssertFalse(registry.lspExtensions.contains("harn.prompt"))
    }

    func testPromptCommentTogglingClosesItsDelimiter() {
        let prompt = registry.lineCommentDelimiters(forExtension: "harn-prompt")
        XCTAssertEqual(prompt.prefix, "{{#")
        XCTAssertEqual(prompt.suffix, "#}}")

        // A language whose line comment is not its block opener gets no suffix.
        let swift = registry.lineCommentDelimiters(forExtension: "swift")
        XCTAssertEqual(swift.prefix, "//")
        XCTAssertNil(swift.suffix)
    }

    func testHarnImportsFold() {
        XCTAssertEqual(registry.importKeywords(forExtension: "harn"), ["import "])
    }
}
