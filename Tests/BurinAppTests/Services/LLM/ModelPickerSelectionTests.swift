import XCTest
@testable import BurinApp
@testable import BurinCore
import AcceptanceSupport

/// The model picker draws an "Automatic" card beside explicit model rows.
/// These tests pin the invariant the settings click-through violated: exactly
/// one of them may read as selected at a time, and there is always a way back
/// to Automatic.
@MainActor
final class ModelPickerSelectionTests: XCTestCase {
    private func makeRegistry(_ name: String = #function) -> ModelRegistry {
        let suite = "ModelPickerSelectionTests.\(name).\(UUID().uuidString)"
        let defaults = TestUserDefaults.suite(suite)!
        defaults.removePersistentDomain(forName: suite)
        return ModelRegistry(defaults: defaults, providerRegistry: .bundledCatalogRegistry())
    }

    /// A model that declares no reasoning-effort levels, which is the shape
    /// that made the old picker light up two cards at once.
    private func effortlessModel(_ registry: ModelRegistry) throws -> LLMModel {
        let catalog = ProviderRegistry.shared
        let model = registry.allModels.first { model in
            let entry = catalog.modelEntry(id: model.id, provider: model.provider.harnName)
            guard let entry else { return false }
            return !entry.isDeprecated && entry.reasoningEffortLevels.isEmpty
        }
        return try XCTUnwrap(model, "catalog must contain a model with no reasoning-effort levels")
    }

    // MARK: - The reported defect

    /// Falsifier for the dual-selected state. The pre-fix picker computed the
    /// Automatic card's selection as `selectedReasoningEffort == nil` and each
    /// catalog row's as `provider/id match && selectedReasoningEffort == nil`,
    /// so picking any effortless model satisfied both at once.
    func testExplicitModelPickDeselectsAutomatic() throws {
        let registry = makeRegistry()
        let model = try effortlessModel(registry)

        registry.selectModel(model)

        let selection = ModelPickerSelection(registry: registry)
        XCTAssertTrue(
            selection.isSelectedModel(provider: model.provider, modelID: model.id),
            "the model the user clicked must read as selected"
        )
        XCTAssertFalse(
            selection.isAutomatic,
            "Automatic must not stay selected once the user picks an explicit model"
        )

        // The exact predicate pair the old view used, kept here so this test
        // fails again if either side drifts back to reading only the effort axis.
        let oldAutomaticSelected = registry.selectedReasoningEffort == nil
        let oldRowSelected = registry.selectedProvider == model.provider
            && registry.selectedModelId == model.id
            && registry.selectedReasoningEffort == nil
        XCTAssertTrue(
            oldAutomaticSelected && oldRowSelected,
            "precondition: this model reproduces the original dual-selected state"
        )
    }

    /// Radios are never deselectable on macOS, so the way back to Automatic has
    /// to be its own affordance rather than a second click on the model row.
    func testSelectingAutomaticSupersedesAnExplicitPick() async throws {
        let registry = makeRegistry()
        let model = try effortlessModel(registry)
        registry.selectModel(model)
        XCTAssertFalse(ModelPickerSelection(registry: registry).isAutomatic)

        await registry.selectAutomatic()

        let selection = ModelPickerSelection(registry: registry)
        XCTAssertTrue(selection.isAutomatic, "returning to Automatic must be reachable")
        XCTAssertNil(registry.selectedReasoningEffort, "Automatic clears explicit effort")
        XCTAssertEqual(registry.selectionPreference, .automatic)
        XCTAssertFalse(
            selection.isSelectedModel(provider: model.provider, modelID: model.id),
            "no explicit row may stay selected while Automatic is selected"
        )
    }

    /// The structural guarantee: whatever the registry state, at most one card
    /// reads as selected. Swept across a slice of the catalog.
    func testAtMostOneCardReadsAsSelectedAcrossTheCatalog() async throws {
        let registry = makeRegistry()

        await registry.selectAutomatic()
        let automatic = ModelPickerSelection(registry: registry)
        XCTAssertTrue(automatic.isAutomatic)
        XCTAssertTrue(
            registry.allModels.allSatisfy {
                !automatic.isSelectedModel(provider: $0.provider, modelID: $0.id)
            },
            "Automatic selected means no explicit row is selected"
        )

        let selectable = registry.allModels.filter { registry.catalogEntry(for: $0)?.isDeprecated != true }
        XCTAssertFalse(selectable.isEmpty)
        for model in selectable.prefix(60) {
            XCTAssertTrue(registry.selectModel(model))
            let selection = ModelPickerSelection(registry: registry)
            let selectedRows = registry.allModels.filter {
                selection.isSelectedModel(provider: $0.provider, modelID: $0.id)
            }
            XCTAssertFalse(
                selection.isAutomatic,
                "\(model.id): Automatic must not co-select with an explicit pick"
            )
            XCTAssertEqual(
                selectedRows.count, 1,
                "\(model.id): exactly one row may read as selected"
            )
        }
    }

    /// A transient preflight fallback is neither the user's saved choice nor
    /// Automatic; it must not silently light up the Automatic card.
    func testFallbackRouteDoesNotReadAsAutomatic() async throws {
        let registry = makeRegistry()
        await registry.selectAutomatic()
        let replacement = try XCTUnwrap(
            registry.allModels.first { $0.id != registry.selectedModelId }
        )

        registry.applyFallback(replacement, reason: "provider timed out")

        let selection = ModelPickerSelection(registry: registry)
        XCTAssertFalse(
            selection.isAutomatic,
            "a fallback route is not the Automatic policy and must say so"
        )
        XCTAssertTrue(selection.isFallback)
    }
}
