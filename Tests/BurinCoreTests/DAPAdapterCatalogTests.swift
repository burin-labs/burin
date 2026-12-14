//
//  DAPAdapterCatalogTests.swift
//  BurinCoreTests
//
//  Verifies the bundled dap-servers.json loads, extension/languageId
//  lookups return the right entries, and placeholder expansion + runtime
//  resolution work for candidate paths.
//

import XCTest
@testable import BurinCore

final class DAPAdapterCatalogTests: XCTestCase {

    func testStdioOnlyAdaptersIncluded() {
        // Java / Scala / Ruby are deliberately absent: their official DAP
        // adapters are socket-only and DebugAdapterClient is stdio-only.
        // When TCP transport lands, drop them into the catalog and this
        // test should be updated.
        let catalog = DAPAdapterCatalog()
        for absent in ["java", "scala", "ruby"] {
            XCTAssertNil(
                catalog.config(forLanguageId: absent),
                "\(absent) must stay out of the catalog until TCP transport lands."
            )
        }
    }

    func testExtensionLookup() {
        let catalog = DAPAdapterCatalog()
        XCTAssertEqual(catalog.config(forExtension: "py")?.languageId, "python")
        XCTAssertEqual(catalog.config(forExtension: "PY")?.languageId, "python",
                       "Extension lookups must be case-insensitive.")
        XCTAssertEqual(catalog.config(forExtension: "go")?.languageId, "go")
        XCTAssertEqual(catalog.config(forExtension: "rs")?.languageId, "rust")
        XCTAssertEqual(catalog.config(forExtension: "ts")?.languageId, "typescript")
        XCTAssertEqual(catalog.config(forExtension: "cpp")?.languageId, "cpp")
        XCTAssertNil(catalog.config(forExtension: "abcdefg"),
                     "Unknown extensions should return nil.")
    }

    func testPromptFieldsDefaultForCompiledLanguages() {
        let catalog = DAPAdapterCatalog()
        let go = catalog.config(forLanguageId: "go")
        XCTAssertTrue(go?.promptFields.contains(.program) == true)
        XCTAssertTrue(go?.promptFields.contains(.buildFlags) == true,
                      "Go should expose buildFlags so users can pass `-tags=` to dlv.")
    }

    func testInstallCommandsArePresentForMacOS() {
        let catalog = DAPAdapterCatalog()
        for languageId in ["python", "go", "rust", "swift"] {
            let cfg = catalog.config(forLanguageId: languageId)
            XCTAssertNotNil(cfg?.installCommands.command(for: .macOS),
                            "\(languageId) should have a macOS install command.")
        }
    }

    func testHomePlaceholderExpansion() {
        let expanded = DAPAdapterCatalog.expand("$HOME/.burin/dap/js-debug/x")
        XCTAssertFalse(expanded.contains("$HOME"),
                       "Expansion should strip the $HOME placeholder.")
        XCTAssertTrue(expanded.hasSuffix("/.burin/dap/js-debug/x"))
    }

    func testDefaultLaunchArgsAreDecoded() {
        let catalog = DAPAdapterCatalog()
        let python = catalog.config(forLanguageId: "python")
        XCTAssertEqual(python?.defaultLaunchArgs["justMyCode"] as? Bool, true)
        XCTAssertEqual(python?.defaultLaunchArgs["console"] as? String, "internalConsole")
    }

    func testHarnIsNotInDAPCatalog() {
        // Harn is debugged via the dedicated `startHarn` path + host bridge,
        // NOT the generic catalog. If someone adds a Harn entry here, the
        // generic launcher will stomp the bridge installation.
        let catalog = DAPAdapterCatalog()
        XCTAssertNil(catalog.config(forLanguageId: "harn"),
                     "Harn must not appear in the DAP catalog.")
        XCTAssertNil(catalog.config(forExtension: "harn"),
                     "Harn's .harn extension must not appear in the DAP catalog.")
    }
}
