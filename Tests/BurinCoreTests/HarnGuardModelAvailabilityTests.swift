import XCTest
@testable import BurinCore

final class HarnGuardModelAvailabilityTests: XCTestCase {

    override func tearDown() {
        HarnGuardModelSnapshotCache.clear()
        super.tearDown()
    }

    func testNoModelsYieldsNoneActiveAndKeepsPreferred() {
        let availability = HarnGuardModelAvailability.resolve(
            preferredModelID: HarnGuardModelManager.recommendedModelID,
            models: [],
            neuralRuntimeFeatureEnabled: true,
            neuralCompanionPresent: true
        )

        XCTAssertEqual(availability.effectiveActiveModelID, nil)
        XCTAssertTrue(availability.selectableModels.isEmpty)
        XCTAssertEqual(availability.preferredModelID, HarnGuardModelManager.recommendedModelID)
        XCTAssertTrue(availability.retainsPreInstallPreference)
        XCTAssertTrue(availability.fallbackProtectionSummary.localizedCaseInsensitiveContains("heuristic"))
    }

    func testInstalledHealthyBecomesEffectiveWhenRuntimeAvailable() {
        let models = [
            model(id: HarnGuardModelManager.recommendedModelID, installed: true, integrity: .ok),
            model(id: "llama-prompt-guard-2-86m", installed: false, integrity: .notInstalled, gated: true)
        ]

        let availability = HarnGuardModelAvailability.resolve(
            preferredModelID: HarnGuardModelManager.recommendedModelID,
            models: models,
            neuralRuntimeFeatureEnabled: true,
            neuralCompanionPresent: true
        )

        XCTAssertEqual(availability.effectiveActiveModelID, HarnGuardModelManager.recommendedModelID)
        XCTAssertEqual(availability.selectableModels.map(\.id), [HarnGuardModelManager.recommendedModelID])
        XCTAssertFalse(availability.retainsPreInstallPreference)
    }

    func testInstalledCorruptIsNotSelectableOrEffective() {
        let models = [
            model(id: HarnGuardModelManager.recommendedModelID, installed: true, integrity: .failed)
        ]

        let availability = HarnGuardModelAvailability.resolve(
            preferredModelID: HarnGuardModelManager.recommendedModelID,
            models: models,
            neuralRuntimeFeatureEnabled: true,
            neuralCompanionPresent: true
        )

        XCTAssertNil(availability.effectiveActiveModelID)
        XCTAssertTrue(availability.selectableModels.isEmpty)
        XCTAssertEqual(availability.preferredModelID, HarnGuardModelManager.recommendedModelID)
    }

    func testRuntimeDisabledYieldsNoneEvenWhenInstalledHealthy() {
        let models = [
            model(id: HarnGuardModelManager.recommendedModelID, installed: true, integrity: .ok)
        ]

        let availability = HarnGuardModelAvailability.resolve(
            preferredModelID: HarnGuardModelManager.recommendedModelID,
            models: models,
            neuralRuntimeFeatureEnabled: false,
            neuralCompanionPresent: true
        )

        XCTAssertEqual(availability.neuralRuntime, .featureFlagOff)
        XCTAssertNil(availability.effectiveActiveModelID)
        XCTAssertEqual(availability.selectableModels.map(\.id), [HarnGuardModelManager.recommendedModelID])
        XCTAssertTrue(availability.fallbackProtectionSummary.localizedCaseInsensitiveContains("disabled"))
    }

    func testRuntimeMissingCompanionYieldsNoneEvenWhenInstalledHealthy() {
        let models = [
            model(id: HarnGuardModelManager.recommendedModelID, installed: true, integrity: .ok)
        ]

        let availability = HarnGuardModelAvailability.resolve(
            preferredModelID: HarnGuardModelManager.recommendedModelID,
            models: models,
            neuralRuntimeFeatureEnabled: true,
            neuralCompanionPresent: false
        )

        XCTAssertEqual(availability.neuralRuntime, .companionMissing)
        XCTAssertNil(availability.effectiveActiveModelID)
        XCTAssertTrue(availability.fallbackProtectionSummary.localizedCaseInsensitiveContains("companion"))
    }

    func testSelectedModelRemovedKeepsPreferenceButClearsEffective() {
        let preferred = HarnGuardModelManager.recommendedModelID
        let models = [
            model(id: preferred, installed: false, integrity: .notInstalled),
            model(id: "llama-prompt-guard-2-86m", installed: true, integrity: .ok, gated: true)
        ]

        let availability = HarnGuardModelAvailability.resolve(
            preferredModelID: preferred,
            models: models,
            neuralRuntimeFeatureEnabled: true,
            neuralCompanionPresent: true
        )

        XCTAssertNil(availability.effectiveActiveModelID)
        XCTAssertEqual(availability.preferredModelID, preferred)
        XCTAssertEqual(availability.selectableModels.map(\.id), ["llama-prompt-guard-2-86m"])
        XCTAssertTrue(availability.retainsPreInstallPreference)
        XCTAssertTrue(
            availability.fallbackProtectionSummary.localizedCaseInsensitiveContains("not selected")
        )
        XCTAssertFalse(
            availability.fallbackProtectionSummary.localizedCaseInsensitiveContains(
                "No verified installed neural model is available"
            )
        )
    }

    func testGatedModelUnavailableIsNotEffectiveUntilInstalledAndVerified() {
        let gated = "llama-prompt-guard-2-86m"
        let models = [
            model(id: HarnGuardModelManager.recommendedModelID, installed: false, integrity: .notInstalled),
            model(id: gated, installed: false, integrity: .notInstalled, gated: true)
        ]

        let availability = HarnGuardModelAvailability.resolve(
            preferredModelID: gated,
            models: models,
            neuralRuntimeFeatureEnabled: true,
            neuralCompanionPresent: true
        )

        XCTAssertNil(availability.effectiveActiveModelID)
        XCTAssertTrue(availability.selectableModels.isEmpty)
        XCTAssertEqual(availability.preferredModelID, gated)
    }

    func testResolvedSecurityGuardModelMatchesAvailabilityPolicy() {
        let models = [
            model(id: HarnGuardModelManager.recommendedModelID, installed: false, integrity: .notInstalled)
        ]

        XCTAssertNil(
            HarnGuardModelAvailability.resolvedSecurityGuardModel(
                securityMode: .localMl,
                preferredModelID: HarnGuardModelManager.recommendedModelID,
                models: models,
                neuralRuntimeFeatureEnabled: false,
                neuralCompanionPresent: false
            )
        )

        let healthy = [
            model(id: HarnGuardModelManager.recommendedModelID, installed: true, integrity: .ok)
        ]
        XCTAssertEqual(
            HarnGuardModelAvailability.resolvedSecurityGuardModel(
                securityMode: .localMl,
                preferredModelID: HarnGuardModelManager.recommendedModelID,
                models: healthy,
                neuralRuntimeFeatureEnabled: true,
                neuralCompanionPresent: true
            ),
            HarnGuardModelManager.recommendedModelID
        )

        XCTAssertNil(
            HarnGuardModelAvailability.resolvedSecurityGuardModel(
                securityMode: .spotlight,
                preferredModelID: HarnGuardModelManager.recommendedModelID,
                models: healthy,
                neuralRuntimeFeatureEnabled: true,
                neuralCompanionPresent: true
            )
        )
    }

    func testEmptyPreferredFallsBackToRecommendedID() {
        XCTAssertEqual(
            HarnGuardModelAvailability.normalizedPreferredModelID("  "),
            HarnGuardModelManager.recommendedModelID
        )
        XCTAssertEqual(
            HarnGuardModelAvailability.normalizedPreferredModelID(nil),
            HarnGuardModelManager.recommendedModelID
        )
    }

    func testSnapshotCacheIsProjectScopedAndClearable() {
        let snapshot = HarnGuardModelSnapshot(
            models: [model(id: "a", installed: true, integrity: .ok)],
            binaryPath: "/tmp/harn",
            stateDirectory: "/tmp/guard",
            catalogOutput: "",
            statusOutput: ""
        )
        HarnGuardModelSnapshotCache.store(snapshot, projectRoot: "/proj-a")
        XCTAssertEqual(
            HarnGuardModelSnapshotCache.cachedSnapshot(projectRoot: "/proj-a")?.models.first?.id,
            "a"
        )
        XCTAssertNil(HarnGuardModelSnapshotCache.cachedSnapshot(projectRoot: "/proj-b"))
        HarnGuardModelSnapshotCache.clear()
        XCTAssertNil(HarnGuardModelSnapshotCache.cachedSnapshot(projectRoot: "/proj-a"))
    }

    private func model(
        id: String,
        installed: Bool,
        integrity: HarnGuardModelIntegrity,
        gated: Bool = false
    ) -> HarnGuardModelInfo {
        HarnGuardModelInfo(
            id: id,
            displayName: id,
            licenseId: gated ? "Llama-Community" : "Apache-2.0",
            isDefault: id == HarnGuardModelManager.recommendedModelID,
            isGated: gated,
            isInstalled: installed,
            integrity: integrity
        )
    }
}
