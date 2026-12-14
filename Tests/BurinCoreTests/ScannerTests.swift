//
//  ScannerTests.swift
//  BurinCoreTests
//
//  Coverage for the Swift-side scanner adapter surface that survives after
//  CoreRepoScanner / SymbolExtractor were retired in favor of the Harn
//  hostlib scanner: LSPServerRegistry.
//

import XCTest
@testable import BurinCore

final class ScannerTests: XCTestCase {
    // MARK: - LSPServerRegistry

    func testRegistryResolvesInstalledServer() {
        let registry = LSPServerRegistry()
        // sourcekit-lsp should exist on any macOS with Xcode or CLT
        let resolved = registry.resolve(forExtension: "swift")
        // Don't assert it exists — CI may not have it. Just verify no crash.
        if let resolved = resolved {
            XCTAssertEqual(resolved.languageId, "swift")
            XCTAssertFalse(resolved.executablePath.isEmpty)
        }
    }

    func testRegistryReturnsNilForUnknownExtension() {
        let registry = LSPServerRegistry()
        let resolved = registry.resolve(forExtension: "fortran77")
        XCTAssertNil(resolved)
    }
}
