import Foundation
import AcceptanceSupport
import SwiftUI
import ViewInspector
import XCTest
@testable import BurinCore
@testable import BurinApp

@MainActor
final class AssistantModelRecoveryTests: XCTestCase {
    func testMissingSavedModelOffersAnInstalledModelAndReopensSend() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("assistant-model-recovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try XCTUnwrap(TestUserDefaults.suite("AssistantModelRecovery-\(UUID().uuidString)"))
        let catalog = ProviderRegistry.bundledCatalogRegistry()
        let registry = ModelRegistry(defaults: defaults, providerRegistry: catalog,
                                     modelSelectionPath: root.appendingPathComponent("config.json").path)
        // A named hosted model, not the automatic default: with no measured hosted
        // variant the catalog's automatic choice is local, which is not this case.
        let hosted = try XCTUnwrap(registry.model(
            id: try XCTUnwrap(catalog.qcDefaultModel(provider: "anthropic")), provider: .anthropic
        ))
        registry.selectModel(hosted)
        registry.reconcileLocalModelInventory(provider: .ollama, installed: ["devstral-small-2:24b"])
        await registry.waitForSelection()
        XCTAssertEqual(registry.selectedModel, hosted, "the saved selection must remain until the remedy is chosen")
        let local = try XCTUnwrap(registry.installedLocalModel)

        let missing = HarnLLMEnvironment.Route(
            modelID: hosted.id, catalogProvider: hosted.provider.harnName,
            runtimeProvider: hosted.provider.harnName, supply: .unavailable, explanation: "No provider supply"
        )
        let blocked = await ModelAccessReadiness(routeProjection: { missing }).evaluate()
        let report = ReadinessReport(findings: [ReadinessFinding(check: .modelAccess, outcome: blocked)])
        XCTAssertEqual(report.blockers.count, 1)
        XCTAssertTrue(ComposerSendGate.readinessBlocksSend(hasEvaluated: true, report: report))
        let banner = SessionReadinessBanner(report: report, modelRegistry: registry)
        let title = L10n.LLMPanelExt.useInstalledModel(local.displayName ?? local.name)
        let action = try banner.inspect().find(BurinActionButton.self, where: { try $0.actualView().title == title })
        XCTAssertEqual(try action.accessibilityHint().string(), "Switch the assistant to a model installed on this Mac")
        let remedy = try action.find(button: title)
        try remedy.tap()
        await registry.waitForSelection()
        XCTAssertEqual(registry.selectedModel, local)

        let recovered = await ModelAccessReadiness(routeProjection: {
            HarnLLMEnvironment.route(providerName: registry.selectedModel.provider.harnName, modelName: registry.selectedModel.id)
        }, localObservation: .init(modelID: local.id, baseURL: "http://127.0.0.1:11434", outcome: .available)).evaluate()
        XCTAssertEqual(recovered, .ok)
        let ready = ReadinessReport(findings: [ReadinessFinding(check: .modelAccess, outcome: recovered)])
        XCTAssertEqual(ready.findings.count, 1)
        XCTAssertTrue(ComposerSendGate.canSend(isProcessing: false, hasDraft: true, readinessHasEvaluated: true,
                                             readinessBlocks: ComposerSendGate.readinessBlocksSend(hasEvaluated: true, report: ready)))
    }
}
