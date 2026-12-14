//
//  LanguageConfigTests.swift
//  BurinCoreTests
//
//  Smoke tests for LanguageConfig: verify key languages load correctly
//  and scaffoldStub values are set from JSON configs.
//

import Foundation
import XCTest
@testable import BurinCore

final class LanguageConfigTests: XCTestCase {

    // MARK: - Registry loads

    func testLoadFromResourcesIncludesExpectedLanguages() {
        let configs = LanguageConfigRegistry.loadFromResources()
        let ids = Set(configs.map(\.id))
        XCTAssertTrue(ids.contains("typescript"))
        XCTAssertTrue(ids.contains("python"))
        XCTAssertTrue(ids.contains("swift"))
        XCTAssertTrue(ids.contains("rust"))
    }

    func testCanonPackManifestLoadsFromBundledPipelineResources() {
        let registry = CanonPackRegistry.shared
        XCTAssertGreaterThanOrEqual(registry.packs.count, 30)
        XCTAssertEqual(registry.pack(forExtension: "pyw")?.id, "python")
        XCTAssertEqual(registry.pack(forExtension: "zon")?.id, "zig")
        XCTAssertEqual(registry.pack(forFileName: "services/Dockerfile")?.id, "dockerfile")
        XCTAssertEqual(registry.packs(forExtension: "h").map(\.id), ["c", "cpp"])
    }

    func testCanonPackRoutesCoverBundledLanguageConfigExtensions() {
        let canon = CanonPackRegistry.shared
        for config in LanguageConfigRegistry.shared.configs {
            for ext in config.extensions {
                let matchingIDs = Set(canon.packs(forExtension: ext).map(\.id))
                XCTAssertTrue(
                    matchingIDs.contains(config.id),
                    "canon-packs.json must declare \(config.id) extension \(ext)"
                )
            }
        }
    }

    // A new catalog language needs a scaffold, and validation is required unless
    // the catalog deliberately leaves it to a project-level build command.
    func testEveryLanguageHasScaffoldAndDeclaredFastCheckPolicy() {
        let configs = LanguageConfigRegistry.loadFromResources()
        let fastCheckExceptions: Set<String> = ["c", "cpp", "java", "kotlin"]
        let missingFastChecks = Set(configs.filter { ($0.fastCheck ?? "").isEmpty }.map(\.id))
        XCTAssertEqual(missingFastChecks, fastCheckExceptions)
        for config in configs {
            XCTAssertFalse((config.scaffoldStub ?? "").isEmpty, "\(config.id) needs a scaffold body")
        }
    }

    func testTestOutputFingerprintsLoadFromLanguageConfigs() {
        let swift = LanguageConfigRegistry.shared.config(forExtension: "swift")
        XCTAssertEqual(swift?.testOutputFingerprints, ["XCTAssert", "Test Case"])

        let rust = LanguageConfigRegistry.shared.config(forExtension: "rs")
        XCTAssertTrue(rust?.testOutputFingerprints?.contains("assert_eq!") ?? false)
    }

    // MARK: - Test-symbol + line-comment conventions from JSON configs
    // (consumed by lib/runtime/template.harn via catalog_test_symbol / line_comment_prefix)

    func testTestSymbolConventionsLoadFromLanguageConfigs() {
        let python = LanguageConfigRegistry.shared.config(forExtension: "py")
        XCTAssertEqual(python?.testSymbolPrefix, "test_")
        XCTAssertEqual(python?.testSymbolCase, "snake")

        let go = LanguageConfigRegistry.shared.config(forExtension: "go")
        XCTAssertEqual(go?.testSymbolPrefix, "Test")
        XCTAssertEqual(go?.testSymbolCase, "pascal")

        let rust = LanguageConfigRegistry.shared.config(forExtension: "rs")
        XCTAssertEqual(rust?.testSymbolPrefix, "test_")
        XCTAssertEqual(rust?.testSymbolCase, "snake")

        let swift = LanguageConfigRegistry.shared.config(forExtension: "swift")
        XCTAssertEqual(swift?.testSymbolPrefix, "test")
        XCTAssertEqual(swift?.testSymbolCase, "pascal")
    }

    func testLineCommentLoadsFromLanguageConfigs() {
        XCTAssertEqual(LanguageConfigRegistry.shared.config(forExtension: "py")?.lineComment, "#")
        XCTAssertEqual(LanguageConfigRegistry.shared.config(forExtension: "rb")?.lineComment, "#")
        XCTAssertEqual(LanguageConfigRegistry.shared.config(forExtension: "lua")?.lineComment, "--")
        // Canonical shell profile (sh/bash/zsh) carries the "#" that fixes the old
        // scaffold_comment_prefix latent bug for the shell language id.
        XCTAssertEqual(LanguageConfigRegistry.shared.config(forExtension: "sh")?.lineComment, "#")
        XCTAssertEqual(LanguageConfigRegistry.shared.config(forExtension: "bash")?.lineComment, "#")
        // Languages without a declared lineComment fall back to the "//" default in the pipeline.
        XCTAssertNil(LanguageConfigRegistry.shared.config(forExtension: "go")?.lineComment)
    }

    func testTestCommandAliasesLoadFromLanguageConfigs() {
        let kotlin = LanguageConfigRegistry.shared.config(forExtension: "kt")
        XCTAssertTrue(kotlin?.testCommandAliases?.contains("./gradlew") ?? false)

        let typescript = LanguageConfigRegistry.shared.config(forExtension: "ts")
        XCTAssertTrue(typescript?.testCommandAliases?.contains("vitest") ?? false)
    }

    /// The Swift registry and the Harn pipelines share
    /// `pipelines/data/language-catalog.json`. Every entry must decode cleanly
    /// into `LanguageConfig` (all non-optional keys present), and the catalog's
    /// dedicated `c` entry must reach the registry so C files are recognized —
    /// the Swift host previously folded C into `cpp` and had no standalone `c`.
    func testEveryCatalogEntryDecodesIncludingC() {
        let configs = LanguageConfigRegistry.loadFromResources()
        let ids = Set(configs.map(\.id))
        XCTAssertTrue(ids.contains("c"), "the shared catalog's `c` entry must decode into the registry")
        XCTAssertTrue(ids.contains("cpp"), "`cpp` must remain a distinct registry entry")

        let cConfig = configs.first { $0.id == "c" }
        XCTAssertEqual(cConfig?.extensions, ["c", "h"])

        // `.c` now routes to the C config; `.h` stays routed to C++ (the canon
        // `cpp` pack claims `.h` after the `c` pack, so header ambiguity is
        // resolved to C++ exactly as before this entry existed).
        XCTAssertEqual(LanguageConfigRegistry.shared.config(forExtension: "c")?.id, "c")
        XCTAssertEqual(LanguageConfigRegistry.shared.config(forExtension: "h")?.id, "cpp")
    }

    // MARK: - Lookup behavior

    func testUnknownExtensionReturnsNil() {
        let config = LanguageConfigRegistry.shared.config(forExtension: "xyz123")
        XCTAssertNil(config)
    }

    func testExtensionLookupIsCaseInsensitiveForResourceExtensions() {
        XCTAssertEqual(LanguageConfigRegistry.shared.config(forExtension: "R")?.id, "r")
        XCTAssertEqual(LanguageConfigRegistry.shared.config(forExtension: "rmd")?.id, "r")
        XCTAssertEqual(LanguageConfigRegistry.shared.config(forExtension: "Rmd")?.id, "r")
    }

    func testExtensionLookupUsesCanonPackRoutesBeforeBundledFallback() {
        XCTAssertEqual(LanguageConfigRegistry.shared.config(forExtension: "pyw")?.id, "python")
        XCTAssertEqual(LanguageConfigRegistry.shared.config(forExtension: ".mts")?.id, "typescript")
        XCTAssertEqual(LanguageConfigRegistry.shared.config(forExtension: "ksh")?.id, "shell")
        XCTAssertEqual(LanguageConfigRegistry.shared.config(forExtension: "zon")?.id, "zig")
        XCTAssertNil(LanguageConfigRegistry.shared.config(forExtension: "md"))
    }

    // MARK: - Test file detection

    func testIsTestFileRust() {
        XCTAssertTrue(LanguageConfigRegistry.shared.isTestFile("parser_test.rs"))
    }

    func testIsTestFileTypeScript() {
        XCTAssertTrue(LanguageConfigRegistry.shared.isTestFile("auth.test.ts"))
    }

    func testIsTestFileMatchesCaseInsensitivePatterns() {
        XCTAssertTrue(LanguageConfigRegistry.shared.isTestFile("WidgetTests.SWIFT"))
    }

    func testIsNotTestFile() {
        XCTAssertFalse(LanguageConfigRegistry.shared.isTestFile("auth.ts"))
    }
}
