//
//  ProviderCatalogLoadTests.swift
//  BurinCoreTests
//
//  A missing or malformed provider catalog must be a recorded failure, not an
//  empty registry that looks healthy. The trap at first model access was the
//  consumer compensating for this swallow.
//

import XCTest
@testable import BurinCore

final class ProviderCatalogLoadTests: XCTestCase {
    func testAValidCatalogProducesStorageAndNoError() throws {
        let data = try XCTUnwrap(ProviderRegistry.bundledCatalogData())
        let loaded = ProviderRegistry.loadCatalog(from: data)

        XCTAssertNil(loaded.error)
        XCTAssertFalse(loaded.storage.models.isEmpty)
        XCTAssertFalse(loaded.storage.providers.isEmpty)
    }

    func testAMissingResourceIsRecordedNotSwallowed() {
        let loaded = ProviderRegistry.loadCatalog(from: nil)

        XCTAssertEqual(loaded.error, .resourceMissing)
        XCTAssertTrue(loaded.storage.models.isEmpty)
        XCTAssertTrue(loaded.storage.providers.isEmpty)
        XCTAssertTrue(loaded.error?.diagnostic.contains("not in the resource bundle") == true)
    }

    func testMalformedJSONIsADecodeFailure() {
        let loaded = ProviderRegistry.loadCatalog(from: Data("{".utf8))

        guard case .decodeFailed(let detail) = loaded.error else {
            return XCTFail("expected decodeFailed, got \(String(describing: loaded.error))")
        }
        XCTAssertFalse(detail.isEmpty)
        XCTAssertTrue(loaded.storage.models.isEmpty)
    }

    func testAnEmptyObjectIsADecodeFailure() {
        let loaded = ProviderRegistry.loadCatalog(from: Data("{}".utf8))

        XCTAssertNotNil(loaded.error)
        XCTAssertTrue(loaded.storage.models.isEmpty)
    }

    func testARegistryBuiltFromMalformedJSONExposesTheError() {
        let registry = ProviderRegistry(
            storage: ProviderRegistry.emptyStorage,
            catalogLoadError: .decodeFailed("expected value")
        )

        XCTAssertEqual(registry.catalogLoadError, .decodeFailed("expected value"))
        XCTAssertTrue(registry.llmModels().isEmpty)
    }
}
