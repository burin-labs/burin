//
//  ProviderDataHandlingTests.swift
//  BurinCoreTests
//
//  The catalog's data-handling declarations were decoded and then dropped at
//  the projection boundary, so the product could not show a person what the
//  provider they picked does with their prompts. These pin that the fact
//  reaches the projection, and that it points in the right direction.
//

import XCTest
@testable import BurinCore

final class ProviderDataHandlingTests: XCTestCase {
    private func storage() throws -> ProviderRegistry.Storage {
        let data = try XCTUnwrap(ProviderRegistry.bundledCatalogData())
        let loaded = ProviderRegistry.loadCatalog(from: data)
        XCTAssertNil(loaded.error)
        return loaded.storage
    }

    private func provider(_ id: String) throws -> ProviderRegistry.Provider {
        try XCTUnwrap(storage().providers.first { $0.name == id }, "\(id) is in the catalog")
    }

    /// The falsifier for the projection itself. Before this change every
    /// provider read as unresearched, which is indistinguishable from a
    /// catalog that declares nothing.
    func testTheVendoredCatalogCarriesDataHandlingIntoTheProjection() throws {
        let declared = try storage().providers.filter { $0.dataHandling != nil }
        XCTAssertFalse(
            declared.isEmpty,
            "the catalog declares data controls; none of them reached the projection"
        )
    }

    /// Direction control. A totality check would pass green on rows classified
    /// backwards, so two providers the catalog classifies oppositely are
    /// asserted to read oppositely.
    func testTwoProvidersAreClassifiedInOppositeDirections() throws {
        let deepseek = try XCTUnwrap(provider("deepseek").dataHandling)
        XCTAssertTrue(
            deepseek.trainsOnAPITraffic,
            "the catalog records DeepSeek as training on API traffic"
        )

        let anthropic = try XCTUnwrap(provider("anthropic").dataHandling)
        XCTAssertFalse(anthropic.trainsOnAPITraffic)
        XCTAssertEqual(anthropic.trainingDefault, "does_not_train")
    }

    /// A privacy claim without a citation is Burin's word for it. Every
    /// declaration must carry at least one published source and the date it
    /// was read.
    func testEveryDeclarationCitesAPublishedSource() throws {
        for provider in try storage().providers {
            guard let handling = provider.dataHandling else { continue }
            XCTAssertFalse(
                handling.sources.isEmpty,
                "\(provider.name) declares a posture with no source"
            )
            XCTAssertTrue(
                handling.sources.allSatisfy { $0.hasPrefix("https://") },
                "\(provider.name) cites a non-HTTPS source"
            )
            XCTAssertFalse(handling.checkedOn.isEmpty, "\(provider.name) has no checked-on date")
        }
    }

    /// "Nobody has checked" must stay distinguishable from "it does not
    /// train". `trainsOnAPITraffic` is false for an unspecified row, but the
    /// row itself is still present, which is what lets the surface say which
    /// of the two it is.
    func testUnspecifiedIsNotReportedAsTraining() throws {
        for provider in try storage().providers {
            guard let handling = provider.dataHandling, handling.trainingDefault == "unspecified"
            else { continue }
            XCTAssertFalse(handling.trainsOnAPITraffic)
        }
    }
}
