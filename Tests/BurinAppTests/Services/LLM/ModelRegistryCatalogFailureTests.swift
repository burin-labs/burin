//
//  ModelRegistryCatalogFailureTests.swift
//  BurinAppTests
//
//  An empty catalog must not trap ModelRegistry. The readiness check is what
//  blocks the turn; constructing the picker is not a crash site.
//

import XCTest
@testable import BurinApp
@testable import BurinCore
import AcceptanceSupport

@MainActor
final class ModelRegistryCatalogFailureTests: XCTestCase {
    func testLoadModelsFromConfigReturnsEmptyInsteadOfTrapping() {
        let registry = ProviderRegistry(
            storage: ProviderRegistry.emptyStorage,
            catalogLoadError: .resourceMissing
        )

        XCTAssertEqual(ModelRegistry.loadModelsFromConfig(registry: registry), [])
    }

    func testInitWithAnEmptyCatalogDoesNotTrap() {
        let suite = "ModelRegistryCatalogFailure-\(UUID().uuidString)"
        let defaults = TestUserDefaults.suite(suite)!
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let registry = ProviderRegistry(
            storage: ProviderRegistry.emptyStorage,
            catalogLoadError: .decodeFailed("broken")
        )
        let models = ModelRegistry(
            defaults: defaults,
            providerRegistry: registry,
            modelSelectionPath: NSTemporaryDirectory() + "catalog-failure-config.json"
        )

        XCTAssertTrue(models.builtInModels.isEmpty)
        XCTAssertFalse(models.selectedModel.id.isEmpty)
    }
}
