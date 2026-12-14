//
//  PipelineAdaptabilityTests.swift
//  BurinCoreTests
//
//  Tests for the adaptive pipeline: context-builder.harn generates different
//  context based on task type, and system_prompt_for() adapts the rules.
//

import XCTest
@testable import BurinCore

final class PipelineAdaptabilityTests: XCTestCase {

    // MARK: - Language config loading

    func testLanguageConfigLoadsDefaultTestImports() {
        let config = LanguageConfigRegistry.shared.config(forExtension: "ts")
        XCTAssertNotNil(config?.defaultTestImports)
        XCTAssertFalse(config?.defaultTestImports?.isEmpty ?? true)
    }

    func testLanguageConfigLoadsAssertionPatterns() {
        let config = LanguageConfigRegistry.shared.config(forExtension: "py")
        XCTAssertNotNil(config?.assertionPatterns)
        XCTAssertFalse(config?.assertionPatterns?.isEmpty ?? true)
    }

    // MARK: - Import detection uses config

    func testImportDetectionForTypeScript() {
        let config = LanguageConfigRegistry.shared.config(forExtension: "ts")
        XCTAssertNotNil(config)
        XCTAssertTrue(config!.importPrefixes.contains { "import { x } from 'y'".contains($0) })
    }

    func testImportDetectionForPython() {
        let config = LanguageConfigRegistry.shared.config(forExtension: "py")
        XCTAssertNotNil(config)
        XCTAssertTrue(config!.importPrefixes.contains { "from module import Class".contains($0) })
    }

    func testImportDetectionForGo() {
        let config = LanguageConfigRegistry.shared.config(forExtension: "go")
        XCTAssertNotNil(config)
        XCTAssertTrue(config!.importPrefixes.contains { "import \"fmt\"".contains($0) })
    }
}
