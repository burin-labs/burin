import XCTest
import BurinCore
@testable import BurinApp

@MainActor
final class ConversationModelSelectionTests: XCTestCase {
    func testExplicitCatalogEffortOnlyCrossesRuntimeBoundaryForSelectedModel() throws {
        let registry = ModelRegistry.shared
        let priorModel = registry.selectedModel
        let priorEffort = registry.selectedReasoningEffort
        defer { registry.selectModel(priorModel, reasoningEffort: priorEffort) }

        let deep = try XCTUnwrap(
            ProviderRegistry.shared.modelFamilyPresets().first { $0.id == "deep" }
        )
        registry.selectCatalogSelection(deep.selection)

        let manager = ConversationManager()
        var selectedPayload: [String: HarnValue] = [
            "selected_model": .string(deep.selection.modelID)
        ]
        manager.applyModelSelectionMetadata(to: &selectedPayload)

        XCTAssertEqual(selectedPayload["selected_reasoning_policy"], .string("auto"))
        XCTAssertEqual(
            selectedPayload["selected_reasoning_effort"],
            deep.selection.reasoningEffort.map(HarnValue.string)
        )

        var otherPayload: [String: HarnValue] = ["selected_model": .string("gpt-4o")]
        manager.applyModelSelectionMetadata(to: &otherPayload)
        XCTAssertEqual(otherPayload["selected_reasoning_policy"], .string("auto"))
        XCTAssertNil(otherPayload["selected_reasoning_effort"])
    }
}
