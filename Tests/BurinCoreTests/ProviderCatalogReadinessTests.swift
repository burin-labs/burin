//
//  ProviderCatalogReadinessTests.swift
//  BurinCoreTests
//
//  The catalog check is what turns a recorded load failure into a product
//  remedy instead of a process trap.
//

import XCTest
@testable import BurinCore

final class ProviderCatalogReadinessTests: XCTestCase {
    func testAHealthyCatalogIsLeftAlone() async {
        let outcome = await ProviderCatalogReadiness(loadError: { nil }).evaluate()
        XCTAssertEqual(outcome, .ok)
    }

    func testAMissingCatalogBlocksWithARebuildRemedy() async throws {
        let outcome = await ProviderCatalogReadiness(
            loadError: { .resourceMissing }
        ).evaluate()

        let blocker = try XCTUnwrap(outcome.blocker)
        XCTAssertEqual(blocker.cause, .providerCatalogUnavailable)
        XCTAssertTrue(blocker.summary.contains("model catalog"))
        XCTAssertEqual(blocker.remedy, HarnPromptFailureNotice.runtimeSetupRemedy)
        XCTAssertTrue(blocker.diagnostic?.contains("not in the resource bundle") == true)
        XCTAssertFalse(blocker.message.contains("preconditionFailure"))
    }

    func testAMalformedCatalogKeepsTheDecodeDiagnosticOffThePrimaryLine() async throws {
        let outcome = await ProviderCatalogReadiness(
            loadError: { .decodeFailed("keyNotFound: schema") }
        ).evaluate()

        let blocker = try XCTUnwrap(outcome.blocker)
        XCTAssertEqual(blocker.cause, .providerCatalogUnavailable)
        XCTAssertFalse(blocker.message.contains("keyNotFound"))
        XCTAssertTrue(blocker.diagnostic?.contains("keyNotFound") == true)
    }
}
