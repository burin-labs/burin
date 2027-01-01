import XCTest
@testable import BurinApp
import BurinCore
import AcceptanceSupport

@MainActor
final class ModelRegistryTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDirectory: URL!
    private var modelSelectionPath: String!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "ModelRegistryTests-\(UUID().uuidString)"
        defaults = TestUserDefaults.suite(suiteName)!
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelRegistryTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        modelSelectionPath = tempDirectory.appendingPathComponent("config.json").path
    }

    override func tearDown() async throws {
        defaults = nil
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        suiteName = nil
        try? FileManager.default.removeItem(at: tempDirectory)
        tempDirectory = nil
        modelSelectionPath = nil
        try await super.tearDown()
    }

}

// Cold catalog lifecycle and control events.
extension ModelRegistryTests {
    func testCatalogFailureRefusesTheTurnWithProductWordingAndCanRetry() async throws {
        struct Failure: LocalizedError {
            var errorDescription: String? { "internal-protocol /private/catalog-source" }
        }
        let attempts = MutexBox(initialState: 0)
        let registry = ModelRegistry(
            defaults: defaults, providerRegistry: .bundledCatalogRegistry(), modelSelectionPath: modelSelectionPath,
            catalogLoader: {
                let attempt = attempts.withLock { $0 += 1; return $0 }
                if attempt <= 2 { throw Failure() }
            }
        )
        await registry.waitForSelection()
        XCTAssertNotNil(registry.catalogSelectionError)
        let failed = await registry.beginTurnResolution()
        XCTAssertFalse(failed)
        XCTAssertEqual(registry.selectedModelStatusName, SettingsL10n.Models.modelsUnavailable)
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelSelectionPath))
        let retried = await registry.beginTurnResolution()
        XCTAssertTrue(retried)
        XCTAssertNil(registry.catalogSelectionError)
        XCTAssertEqual(attempts.withLock { $0 }, 3, "retry must reach the loader rather than reinterpret failure as success")
    }

    func testColdCatalogWaitCanStopWithoutStartingATurnOrPersistingAPlaceholder() async throws {
        let catalog = ProviderRegistry.bundledCatalogRegistry()
        let held = AsyncStream<Void>.makeStream()
        let started = AsyncStream<Void>.makeStream()
        let registry = ModelRegistry(
            defaults: defaults, providerRegistry: catalog, modelSelectionPath: modelSelectionPath,
            catalogLoader: {
                started.continuation.yield(())
                var iterator = held.stream.makeAsyncIterator()
                _ = await iterator.next()
            }
        )
        var observation = started.stream.makeAsyncIterator()
        let loading: Void? = await observation.next()
        XCTAssertNotNil(loading)
        XCTAssertTrue(registry.isLoadingCatalog)
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelSelectionPath))
        let stopped = expectation(description: "Stop settles while cold catalog is held")
        let turn = Task { @MainActor in
            let admitted = await registry.beginTurnResolution()
            stopped.fulfill()
            return admitted
        }
        turn.cancel()
        await fulfillment(of: [stopped], timeout: 2)
        let admitted = await turn.value
        XCTAssertFalse(admitted)
        XCTAssertTrue(registry.isLoadingCatalog)
        held.continuation.yield(())
        held.continuation.finish()
        await registry.waitForSelection()
        XCTAssertFalse(registry.isLoadingCatalog)
        let ready = await registry.beginTurnResolution()
        XCTAssertTrue(ready, "the shared load must remain usable after another caller stops")
        XCTAssertNotNil(sharedSelection())
        started.continuation.finish()
    }

    func testExplicitChoiceWinsOverAnOlderAutomaticCatalogRequest() async throws {
        let held = AsyncStream<Void>.makeStream()
        let started = AsyncStream<Void>.makeStream()
        let catalog = ProviderRegistry.bundledCatalogRegistry()
        let registry = ModelRegistry(
            defaults: defaults, providerRegistry: catalog, modelSelectionPath: modelSelectionPath,
            catalogLoader: {
                started.continuation.yield(())
                var iterator = held.stream.makeAsyncIterator()
                _ = await iterator.next()
            }
        )
        var observation = started.stream.makeAsyncIterator()
        let loading: Void? = await observation.next()
        XCTAssertNotNil(loading)
        let chosen = try XCTUnwrap(registry.model(id: "devstral-small-2:24b", provider: .ollama))
        XCTAssertTrue(registry.selectModel(chosen))
        held.continuation.finish()
        await registry.waitForSelection()
        XCTAssertEqual(registry.selectedModel, chosen)
        XCTAssertEqual(registry.selectionPreference, .user)
        XCTAssertEqual(sharedSelection()?.modelID, chosen.id)
        started.continuation.finish()
    }

}

extension ModelRegistryTests {
    func testRetiredSelectionKeepsTheActiveRouteAndSavedPreference() throws {
        let catalog = ProviderRegistry.bundledCatalogRegistry()
        let registry = ModelRegistry(defaults: defaults, providerRegistry: catalog, modelSelectionPath: modelSelectionPath)
        let retired = try XCTUnwrap(registry.builtInModels.first {
            catalog.modelEntry(id: $0.id, provider: $0.provider.harnName)?.isDeprecated == true
        })
        let active = try XCTUnwrap(registry.builtInModels.first {
            catalog.modelEntry(id: $0.id, provider: $0.provider.harnName)?.isDeprecated == false
        })
        XCTAssertTrue(registry.selectModel(active))
        let saved = try Data(contentsOf: URL(fileURLWithPath: modelSelectionPath))
        let changed = MutexBox(initialState: 0)
        let observer = NotificationCenter.default.addObserver(forName: .modelChanged, object: nil, queue: nil) { _ in
            changed.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        XCTAssertFalse(registry.selectModel(retired))
        let refusal = try XCTUnwrap(registry.selectionRefusal)
        XCTAssertEqual(refusal.code, "model_retired")
        XCTAssertEqual(refusal.modelID, retired.id)
        XCTAssertEqual(refusal.successor, registry.catalogEntry(for: retired)?.deprecationSupersededBy)
        XCTAssertTrue(refusal.message.contains(retired.id))
        if let successor = refusal.successor { XCTAssertTrue(refusal.message.contains(successor)) }
        XCTAssertEqual(registry.selectedModel, active)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: modelSelectionPath)), saved)
        XCTAssertEqual(changed.withLock { $0 }, 0)
        XCTAssertTrue(registry.selectModel(active))
        XCTAssertNil(registry.selectionRefusal)
        XCTAssertEqual(changed.withLock { $0 }, 1, "The same observer must receive an accepted selection")
    }

    func testProviderSelectionSkipsRetiredCatalogDefaultsAndExactMatches() throws {
        let catalog = ProviderRegistry.bundledCatalogRegistry()
        let registry = ModelRegistry(defaults: defaults, providerRegistry: catalog, modelSelectionPath: modelSelectionPath)
        for provider in [LLMProviderType.openai, .anthropic] {
            let first = try XCTUnwrap(registry.modelsForProvider(provider).first)
            XCTAssertNotNil(registry.retirementRefusal(for: first), "The regression must reach a retired first row")
            let replacement = try XCTUnwrap(registry.nearestModel(for: first, provider: provider))
            XCTAssertNil(registry.retirementRefusal(for: replacement), "Even an exact retired match must be excluded")
            XCTAssertTrue(registry.selectProvider(provider))
            XCTAssertEqual(registry.selectedProvider, provider)
            XCTAssertNil(registry.retirementRefusal(for: registry.selectedModel))
            XCTAssertNil(registry.selectionRefusal)
            guard case .value(let saved) = ModelSelectionSettings.load(path: modelSelectionPath) else {
                return XCTFail("An accepted provider switch must persist its selected model")
            }
            XCTAssertEqual(saved.provider, provider.harnName)
            XCTAssertEqual(saved.modelID, registry.selectedModelId)
        }
    }

    func testSavedRetiredModelCannotResolveForANewTurn() async throws {
        let catalog = ProviderRegistry.bundledCatalogRegistry()
        let retired = try XCTUnwrap(catalog.llmModels().first {
            catalog.modelEntry(id: $0.id, provider: $0.provider.harnName)?.isDeprecated == true
        })
        let settings = try XCTUnwrap(ModelSelectionSettings(
            provider: retired.provider.harnName, modelID: retired.id, preference: .user, reasoningEffort: nil
        ))
        try ModelSelectionSettings.persist(settings, path: modelSelectionPath)
        let registry = ModelRegistry(defaults: defaults, providerRegistry: catalog, modelSelectionPath: modelSelectionPath)
        let admitted = await registry.beginTurnResolution()
        XCTAssertFalse(admitted)
        XCTAssertEqual(registry.selectionRefusal?.modelID, retired.id)
        XCTAssertEqual(registry.selectionRefusal?.code, "model_retired")
    }

    func testAnonymousDefaultUsesCatalogLocalVariant() async throws {
        let catalog = ProviderRegistry.bundledCatalogRegistry()
        let registry = ModelRegistry(defaults: defaults, providerRegistry: catalog)
        await registry.waitForSelection()
        let local = try XCTUnwrap(
            catalog.resolve(modelID: "local")
        )

        XCTAssertEqual(registry.selectedModelId, local.modelID)
        XCTAssertEqual(registry.selectedModel.provider.rawValue.lowercased(), local.provider.lowercased())
        XCTAssertEqual(registry.selectionPreference, .automatic)
        XCTAssertEqual(registry.selectionOriginLabel, "Automatic")
    }

    func testAutomaticDefaultMovesToAnInstalledOllamaModelButAUserChoiceStays() async throws {
        let catalog = ProviderRegistry.bundledCatalogRegistry()
        let registry = ModelRegistry(
            defaults: defaults,
            providerRegistry: catalog,
            modelSelectionPath: modelSelectionPath
        )
        let local = try XCTUnwrap(catalog.resolve(modelID: "local"))
        await registry.waitForSelection()
        XCTAssertEqual(registry.selectedModelId, local.modelID)

        registry.reconcileLocalModelInventory(provider: .ollama, installed: ["devstral-small-2:24b"])
        await registry.waitForSelection()
        XCTAssertEqual(registry.selectedModelId, "devstral-small-2:24b")
        XCTAssertEqual(registry.selectedProvider, .ollama)
        XCTAssertEqual(registry.selectionPreference, .automatic)

        // Relaunch with Ollama stopped: an unread runtime is no reason to swap
        // one local model for another the user also may not have.
        let relaunched = ModelRegistry(
            defaults: defaults,
            providerRegistry: catalog,
            modelSelectionPath: modelSelectionPath
        )
        relaunched.reconcileLocalModelInventory(provider: .ollama, installed: nil)
        await relaunched.waitForSelection()
        XCTAssertEqual(relaunched.selectedModelId, "devstral-small-2:24b")
        relaunched.reconcileLocalModelInventory(provider: .ollama, installed: [local.modelID])
        await relaunched.waitForSelection()
        XCTAssertEqual(relaunched.selectedModelId, local.modelID, "a fresh read still moves it")

        // A user who picked the variant keeps it, installed or not.
        let variant = try XCTUnwrap(registry.model(id: local.modelID, provider: .ollama))
        registry.selectModel(variant)
        registry.reconcileLocalModelInventory(provider: .ollama, installed: ["devstral-small-2:24b"])
        await registry.waitForSelection()
        XCTAssertEqual(registry.selectedModelId, local.modelID)
        XCTAssertEqual(registry.selectionPreference, .user)
    }

    /// The assistant asks the local server often, and redraws for each change.
    func testTheSameReportFromALocalServerChangesNothing() async throws {
        let registry = ModelRegistry(
            defaults: defaults, providerRegistry: ProviderRegistry.bundledCatalogRegistry(), modelSelectionPath: modelSelectionPath
        )
        await registry.waitForSelection()
        var changes = 0
        let watch = registry.objectWillChange.sink { changes += 1 }
        defer { watch.cancel() }

        registry.reconcileLocalModelInventory(provider: .ollama, installed: nil)
        await registry.waitForSelection()
        XCTAssertEqual(changes, 0, "no server answered before either")

        registry.reconcileLocalModelInventory(provider: .ollama, installed: ["devstral-small-2:24b"])
        await registry.waitForSelection()
        XCTAssertEqual(registry.selectedModelId, "devstral-small-2:24b")
        changes = 0
        registry.reconcileLocalModelInventory(provider: .ollama, installed: ["devstral-small-2:24b"])
        await registry.waitForSelection()
        XCTAssertEqual(changes, 0)
    }

    func testUnusableSavedChoiceIsKeptAndAnInstalledModelIsOffered() async throws {
        let catalog = ProviderRegistry.bundledCatalogRegistry()
        let registry = ModelRegistry(
            defaults: defaults,
            providerRegistry: catalog,
            modelSelectionPath: modelSelectionPath
        )
        let catalogRoute = try await catalog.defaultModel(for: .catalog)
        let catalogDefault = try XCTUnwrap(catalogRoute)
        let hosted = try XCTUnwrap(
            registry.model(id: catalogDefault.modelID, provider: try XCTUnwrap(LLMProviderType.fromRegistryName(catalogDefault.provider)))
        )
        registry.selectModel(hosted)
        XCTAssertNil(registry.installedLocalModel, "nothing is offered before a runtime is read")

        registry.reconcileLocalModelInventory(provider: .ollama, installed: ["devstral-small-2:24b"])
        await registry.waitForSelection()
        XCTAssertEqual(registry.selectedModel, hosted)
        XCTAssertEqual(registry.selectionPreference, .user)
        XCTAssertEqual(registry.installedLocalModel?.id, "devstral-small-2:24b")

        registry.reconcileLocalModelInventory(provider: .ollama, installed: ["not-in-catalog:7b"])
        await registry.waitForSelection()
        XCTAssertNil(registry.installedLocalModel)
    }

    /// The Ollama banner reads the host core's membership verdict. A lookalike
    /// tag that only shares the selected id as a prefix is not that model, and
    /// an inventory with no supported model says so instead of a lone pull hint.
    func testOllamaBannerFollowsHostCoreMembership() async throws {
        let catalog = ProviderRegistry.bundledCatalogRegistry()
        let registry = ModelRegistry(defaults: defaults, providerRegistry: catalog, modelSelectionPath: modelSelectionPath)
        let local = try XCTUnwrap(catalog.resolve(modelID: "local"))
        let selected = try XCTUnwrap(registry.model(id: local.modelID, provider: .ollama))
        registry.selectModel(selected)
        await registry.waitForSelection()
        func probe(_ tags: [[String: Any]]) async -> LLMPanelView.BannerInfo? {
            let data = try? JSONSerialization.data(withJSONObject: ["models": tags])
            registry.reconcileLocalModelInventory(
                provider: .ollama,
                installed: data.flatMap(OllamaPreflight.installedModelNames(fromTags:))
            )
            await registry.waitForSelection()
            XCTAssertEqual(registry.selectedModel, selected)
            return LLMPanelView.ollamaBanner(
                available: true, membership: registry.localMembership(of: selected), modelID: selected.id
            )
        }
        func banner(_ installed: [String]?) async -> String? {
            guard let installed else {
                registry.reconcileLocalModelInventory(provider: .ollama, installed: nil)
                await registry.waitForSelection()
                return LLMPanelView.ollamaBanner(
                    available: true, membership: registry.localMembership(of: selected), modelID: selected.id
                )?.message
            }
            return await probe(installed.map { ["name": $0] })?.message
        }

        let unsupported = L10n.LLMPanelExt.noSupportedLocalModel(local.modelID)
        XCTAssertTrue(unsupported.hasPrefix("No supported local model is available."))
        let lookalike = await probe([["name": "\(local.modelID)-other"]])
        XCTAssertEqual(lookalike?.message, unsupported)
        XCTAssertEqual(lookalike?.action?.title, L10n.LLMPanelExt.openOfflineDemo)
        let unnamedRow = await probe([["name": "qwen2.5-coder:7b"], ["size": 1]])
        XCTAssertNil(unnamedRow, "an unreadable list is not a measured absence")
        let uncatalogued = await banner(["qwen2.5-coder:7b"])
        XCTAssertEqual(uncatalogued, unsupported)
        XCTAssertEqual(registry.localMembership(of: selected), .noSupportedInstalled(recommended: local.modelID))
        let otherSupported = await banner(["devstral-small-2:24b"])
        XCTAssertEqual(otherSupported, L10n.LLMPanelExt.modelNotFound(local.modelID))
        let installed = await banner(["\(local.modelID):latest"])
        XCTAssertNil(installed)
        XCTAssertEqual(registry.localMembership(of: selected), .installed, "installed is a verdict, not a missing read")
        let unread = await banner(nil)
        XCTAssertNil(unread)
        XCTAssertNil(registry.localMembership(of: selected), "an unread runtime says nothing")
    }

    func testInstalledModelRemainsReadyWithoutAnUpgradeWarning() async throws {
        let catalog = ProviderRegistry.bundledCatalogRegistry()
        let registry = ModelRegistry(defaults: defaults, providerRegistry: catalog, modelSelectionPath: modelSelectionPath)
        let recommendedRoute = try await catalog.recommendedLocalModel()
        let recommended = try XCTUnwrap(recommendedRoute)
        registry.reconcileLocalModelInventory(provider: .ollama, installed: ["devstral-small-2:24b"])
        await registry.waitForSelection()

        let selected = registry.selectedModel
        XCTAssertEqual(selected.id, "devstral-small-2:24b")
        XCTAssertEqual(registry.selectionPreference, .automatic)
        XCTAssertNotEqual(recommended.modelID, selected.id)
        XCTAssertEqual(
            registry.localMembership(of: selected),
            .installedBelowRecommended(recommended: recommended.modelID)
        )
        let banner = LLMPanelView.ollamaBanner(
            available: true, membership: registry.localMembership(of: selected), modelID: selected.id
        )
        XCTAssertNil(banner, "a working installed model needs no remedy")

        registry.reconcileLocalModelInventory(provider: .ollama, installed: [recommended.modelID])
        await registry.waitForSelection()
        XCTAssertEqual(registry.selectedModel.id, recommended.modelID)
        XCTAssertEqual(registry.localMembership(of: registry.selectedModel), .installed)
    }

    /// Switching provider lands on that provider's catalog default. Catalog
    /// order lists retired snapshots such as Claude 3.5 first.
    func testSwitchingProviderLandsOnTheCatalogDefault() async throws {
        let catalog = ProviderRegistry.bundledCatalogRegistry()
        let registry = ModelRegistry(defaults: defaults, providerRegistry: catalog, modelSelectionPath: modelSelectionPath)
        registry.reconcileLocalModelInventory(provider: .ollama, installed: ["devstral-small-2:24b"])
        await registry.waitForSelection()
        let expectedRoute = try await catalog.providerDefaultModel(provider: "anthropic")
        let expected = try XCTUnwrap(expectedRoute)

        XCTAssertTrue(registry.selectProvider(.anthropic))
        XCTAssertEqual(registry.selectedModel.provider, .anthropic)
        XCTAssertEqual(registry.selectedModel.id, expected.modelID)
        XCTAssertNil(registry.retirementRefusal(for: registry.selectedModel))
    }

    func testChoosingOllamaInOnboardingPicksAnInstalledModel() async throws {
        let registry = ModelRegistry(defaults: defaults, providerRegistry: .bundledCatalogRegistry(), modelSelectionPath: modelSelectionPath)

        let selected = await registry.selectInstalledModel(provider: .ollama, installed: ["llama3.2:latest"])
        XCTAssertTrue(selected)
        XCTAssertEqual(registry.selectedModelId, "llama3.2")
        XCTAssertEqual(registry.selectionPreference, .user)

        let before = registry.selectedModelId
        let absent = await registry.selectInstalledModel(provider: .ollama, installed: ["not-in-catalog:7b"])
        XCTAssertFalse(absent)
        XCTAssertEqual(registry.selectedModelId, before)
    }

    func testPreReleaseUserDefaultsChoiceDoesNotReachANewHome() async throws {
        defaults.set("claude-3-5-sonnet-20241022", forKey: "selectedModelId")
        defaults.set(LLMProviderType.anthropic.rawValue, forKey: "selectedModelProvider")
        let registry = ModelRegistry(defaults: defaults, providerRegistry: .bundledCatalogRegistry(), modelSelectionPath: modelSelectionPath)

        XCTAssertEqual(registry.selectionPreference, .automatic)
        XCTAssertNotEqual(registry.selectedModelId, "claude-3-5-sonnet-20241022")
        XCTAssertNil(sharedSelection(), "nothing is saved before a selection is made")
        registry.reconcileLocalModelInventory(provider: .ollama, installed: ["devstral-small-2:24b"])
        await registry.waitForSelection()
        XCTAssertEqual(registry.selectedModel.provider, .ollama)
        XCTAssertEqual(try XCTUnwrap(sharedSelection()).preference, .automatic)
    }

    func testFallbackChangesEffectiveRouteWithoutErasingPreferredChoice() async throws {
        let registry = ModelRegistry(defaults: defaults, providerRegistry: .bundledCatalogRegistry(), modelSelectionPath: modelSelectionPath)
        let preferred = try XCTUnwrap(
            registry.modelsForProvider(.llamacpp)
                .first { $0.id == "qwen3.6-35b-a3b-ud-q4-k-xl" }
        )
        let fallback = try XCTUnwrap(
            registry.model(id: "devstral-small-2:24b", provider: .ollama)
        )
        registry.selectModel(preferred)

        registry.applyFallback(fallback, reason: "llama-server unavailable")
        XCTAssertEqual(registry.selectedModel, fallback)
        XCTAssertEqual(registry.selectionFallbackReason, "llama-server unavailable")
        XCTAssertEqual(registry.selectionOriginLabel, "Fallback")
        XCTAssertEqual(try XCTUnwrap(sharedSelection()).modelID, preferred.id)

        await registry.beginTurnResolution()
        XCTAssertEqual(registry.selectedModel, preferred)
        XCTAssertNil(registry.selectionFallbackReason)
    }

    func testModelsForProvider() {
        let registry = ModelRegistry(defaults: defaults, providerRegistry: .bundledCatalogRegistry(), modelSelectionPath: modelSelectionPath)

        let anthropicModels = registry.modelsForProvider(.anthropic)
        XCTAssertGreaterThanOrEqual(anthropicModels.count, 3)
        XCTAssert(anthropicModels.allSatisfy { $0.provider == .anthropic })

        let openaiModels = registry.modelsForProvider(.openai)
        XCTAssertGreaterThanOrEqual(openaiModels.count, 2)
        XCTAssert(openaiModels.allSatisfy { $0.provider == .openai })

        let ollamaModels = registry.modelsForProvider(.ollama)
        XCTAssertGreaterThanOrEqual(ollamaModels.count, 3)
        XCTAssert(ollamaModels.allSatisfy { $0.provider == .ollama })
    }

    func testModelSelection() throws {
        let registry = ModelRegistry(defaults: defaults, providerRegistry: .bundledCatalogRegistry())
        let model = try XCTUnwrap(registry.modelsForProvider(.openai).first {
            registry.catalogEntry(for: $0)?.isDeprecated == false
        })
        XCTAssertTrue(registry.selectModel(model))
        XCTAssertEqual(registry.selectedModel.name, model.name)
        XCTAssertEqual(registry.selectedModel.provider, .openai)
        XCTAssertTrue(registry.selectedModel.supportsTools)
    }

    func testStatusUsesCompactCatalogNameWhilePickerIdentityStaysFull() throws {
        let registry = ModelRegistry(defaults: defaults, providerRegistry: .bundledCatalogRegistry())
        let model = try XCTUnwrap(
            registry.modelsForProvider(.llamacpp)
                .first { $0.id == "qwen3.6-35b-a3b-ud-q4-k-xl" }
        )

        registry.selectModel(model)

        XCTAssertEqual(model.name, "Qwen3.6 35B (Unsloth Q4_K_XL, llama.cpp)")
        XCTAssertEqual(model.displayName, "Qwen3.6 35B Q4")
        XCTAssertEqual(registry.selectedModelStatusName, "Qwen3.6 35B Q4")
        XCTAssertEqual(
            registry.selectedModelDisplayName,
            "Qwen3.6 35B (Unsloth Q4_K_XL, llama.cpp)"
        )
    }

    func testCatalogSelectionPersistsExplicitReasoningEffort() throws {
        let registry = ModelRegistry(defaults: defaults, providerRegistry: .bundledCatalogRegistry(), modelSelectionPath: modelSelectionPath)
        let deep = try XCTUnwrap(
            ProviderRegistry.shared.modelFamilyPresets().first { $0.id == "deep" }
        )

        registry.selectCatalogSelection(deep.selection)

        XCTAssertEqual(registry.selectedModel.id, deep.selection.modelID)
        XCTAssertEqual(registry.selectedReasoningEffort, deep.selection.reasoningEffort)
        let persisted = try XCTUnwrap(sharedSelection())
        XCTAssertEqual(persisted.reasoningEffort, deep.selection.reasoningEffort)
        XCTAssertEqual(persisted.provider, deep.selection.provider)
        XCTAssertEqual(persisted.modelID, deep.selection.modelID)
        // The label is the family's own word for the preset's effort, which a
        // catalog refresh may rename; hold the display to that word.
        let family = try XCTUnwrap(ProviderRegistry.shared.modelFamily(id: deep.familyID))
        let effortLabel = try XCTUnwrap(
            family.dimensions
                .filter { $0.kind == "reasoning_effort" }
                .flatMap(\.orderedValues)
                .first { $0.value == deep.selection.reasoningEffort }?
                .label
        )
        XCTAssertNotEqual(effortLabel, deep.selection.reasoningEffort)
        XCTAssertEqual(registry.selectedReasoningEffortLabel, effortLabel)
        XCTAssertTrue(registry.selectedModelDisplayName.contains(effortLabel))
    }

    func testSelectingUnsupportedModelClearsExplicitReasoningEffort() throws {
        let registry = ModelRegistry(defaults: defaults, providerRegistry: .bundledCatalogRegistry(), modelSelectionPath: modelSelectionPath)
        let deep = try XCTUnwrap(
            ProviderRegistry.shared.modelFamilyPresets().first { $0.id == "deep" }
        )
        registry.selectCatalogSelection(deep.selection)
        XCTAssertNotNil(registry.selectedReasoningEffort)

        let model = try XCTUnwrap(
            registry.allModels.first {
                guard let entry = registry.catalogEntry(for: $0) else { return false }
                return !entry.isDeprecated && entry.reasoningEffortLevels.isEmpty
            }
        )
        XCTAssertTrue(registry.selectModel(model))

        XCTAssertNil(registry.selectedReasoningEffort)
        XCTAssertNil(try XCTUnwrap(sharedSelection()).reasoningEffort)
        XCTAssertEqual(registry.selectedModelDisplayName, model.name)
    }

    func testInvalidStoredReasoningEffortRepairsToAutomatic() throws {
        try persistShared(provider: "openai", modelID: "gpt-4o", reasoningEffort: "xhigh")

        let registry = ModelRegistry(defaults: defaults, providerRegistry: .bundledCatalogRegistry(), modelSelectionPath: modelSelectionPath)

        XCTAssertNil(registry.selectedReasoningEffort)
    }

    func testReturningToAutomaticKeepsModelAndClearsExplicitEffort() throws {
        let registry = ModelRegistry(defaults: defaults, providerRegistry: .bundledCatalogRegistry(), modelSelectionPath: modelSelectionPath)
        let deep = try XCTUnwrap(
            ProviderRegistry.shared.modelFamilyPresets().first { $0.id == "deep" }
        )
        registry.selectCatalogSelection(deep.selection)
        let selectedModel = registry.selectedModel

        registry.selectModel(selectedModel)

        XCTAssertEqual(registry.selectedModel, selectedModel)
        XCTAssertNil(registry.selectedReasoningEffort)
        XCTAssertNil(try XCTUnwrap(sharedSelection()).reasoningEffort)
    }

    func testModelSelectionFallback() throws {
        try persistShared(provider: "openai", modelID: "nonexistent-model")
        let registry = ModelRegistry(defaults: defaults, providerRegistry: .bundledCatalogRegistry(), modelSelectionPath: modelSelectionPath)
        XCTAssertEqual(registry.selectedModel.provider, .openai)
        XCTAssertEqual(registry.selectedModelId, registry.selectedModel.id)
    }

    func testProviderInfoProjectsEachSelectedProvider() async throws {
        let registry = ModelRegistry(defaults: defaults, providerRegistry: .bundledCatalogRegistry(), modelSelectionPath: modelSelectionPath)
        await registry.waitForSelection()
        for provider in [LLMProviderType.anthropic, .openai, .ollama] {
            let model = try XCTUnwrap(registry.modelsForProvider(provider).first {
                registry.catalogEntry(for: $0)?.isDeprecated == false
            }, provider.rawValue)
            XCTAssertTrue(registry.selectModel(model), provider.rawValue)
            let info = registry.createProviderInfo()
            XCTAssertEqual(info.providerName, provider.rawValue)
            XCTAssertEqual(info.modelId, model.id, provider.rawValue)
        }
    }

    func testLocalModelsIncludeConfiguredModel() {
        defaults.set("http://192.168.86.250:8000", forKey: LocalLLMSettings.baseURLDefaultsKey)
        defaults.set("qwen2.5-coder-32b", forKey: LocalLLMSettings.modelIDDefaultsKey)

        let registry = ModelRegistry(defaults: defaults, providerRegistry: .bundledCatalogRegistry())
        let model = registry.modelsForProvider(.local).first { $0.id == "qwen2.5-coder-32b" }

        XCTAssertNotNil(model)
        XCTAssertEqual(model?.provider, .local)
        XCTAssertEqual(model?.name, "qwen2.5-coder-32b")
    }

    /// The model list is cached, so a save has to show on the caller's next line.
    func testASavedLocalModelIsListedAtOnce() {
        let registry = ModelRegistry(defaults: defaults, providerRegistry: .bundledCatalogRegistry())
        XCTAssertFalse(registry.allModels.contains { $0.id == "qwen-saved-later" })
        var redraws = 0
        let observer = registry.objectWillChange.sink { redraws += 1 }
        defer { observer.cancel() }

        LocalLLMSettings.saveConfiguration(
            baseURL: "http://127.0.0.1:8000", modelID: "qwen-saved-later", userDefaults: defaults
        )
        XCTAssertTrue(registry.allModels.contains { $0.id == "qwen-saved-later" })
        XCTAssertGreaterThan(redraws, 0)
    }

    /// The label is kept between redraws, so everything a turn's destination
    /// depends on has to clear it.
    func testAServerOnAnotherComputerIsNeverCalledThisMac() async {
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain) }
        func save(_ address: String) {
            // A turn reads the app's own settings; this registry hears of a save to its suite.
            UserDefaults.standard.setVolatileDomain(
                arguments.merging([LocalLLMSettings.baseURLDefaultsKey: address]) { $1 }, forName: UserDefaults.argumentDomain
            )
            LocalLLMSettings.saveConfiguration(baseURL: address, modelID: "qwen-local", userDefaults: defaults)
        }
        let registry = ModelRegistry(defaults: defaults, providerRegistry: .bundledCatalogRegistry())
        await registry.waitForSelection()
        save("http://127.0.0.1:8000")
        registry.selectModel(LLMModel(id: "qwen-local", name: "Qwen", provider: .local, capabilities: []))
        XCTAssertEqual(registry.selectedRoute(in: nil).supply, .local)
        XCTAssertNil(registry.selectedRoute(in: nil).serverHost)

        for address in ["http://192.168.1.50:8000", "http://studio.local:8000/v1"] {
            save(address)
            XCTAssertNotNil(registry.selectedRoute(in: nil).serverHost, address)
            XCTAssertFalse(registry.selectedRoute(in: nil).shortLabel.contains("this Mac"), address)
        }
        save("http://localhost:8000")
        XCTAssertNil(registry.selectedRoute(in: nil).serverHost)
    }

    func testAKeyInTheProjectsOwnFileChangesItsRouteAndNoOther() async throws {
        let catalog = ProviderRegistry.bundledCatalogRegistry()
        let registry = ModelRegistry(defaults: defaults, providerRegistry: catalog)
        await registry.waitForSelection()
        XCTAssertTrue(registry.modelsForProvider(.groq).contains { registry.selectModel($0) }, "every model is retired")
        let key = try XCTUnwrap(catalog.provider(named: "groq")?.authEnvKeys.first)
        XCTAssertEqual(registry.selectedProvider, .groq)
        let project = tempDirectory.path
        // A folder's own keys count only once it is trusted.
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: project)
        defer { WorkspaceTrustStore.shared.forget(projectRoot: project) }
        try XCTSkipIf(registry.selectedRoute(in: project).supply != .unavailable, "this machine has a key for the provider")

        let changed = expectation(forNotification: WatchedEnvFile.didChange, object: nil) { _ in
            MainActor.assumeIsolated { registry.selectedRoute(in: project).supply == .direct }
        }
        // A reference, because tests turn the system's key store off.
        try "\(key)=\(HarnProviderCredentialBroker.referencePrefix)fixture\n"
            .write(toFile: project + "/.env", atomically: true, encoding: .utf8)
        await fulfillment(of: [changed], timeout: 10)
        XCTAssertEqual(registry.selectedRoute(in: nil).supply, .unavailable)
    }

    func testSwitchingProviderRepairsToAvailableModel() {
        let registry = ModelRegistry(defaults: defaults, providerRegistry: .bundledCatalogRegistry())
        let source = registry.modelsForProvider(.ollama).first!
        registry.selectModel(source)

        registry.selectProvider(.huggingface)

        XCTAssertEqual(registry.selectedProvider, .huggingface)
        XCTAssertEqual(registry.selectedModel.provider, .huggingface)
        XCTAssertTrue(registry.modelsForProvider(.huggingface).contains(registry.selectedModel))
    }

    func testProviderAwareSelectionDistinguishesSameModelIdRoutes() {
        let registry = ModelRegistry(defaults: defaults, providerRegistry: .bundledCatalogRegistry())
        let local = LLMModel(id: "same-id", name: "Same", provider: .local, capabilities: [])
        let ollama = LLMModel(id: "same-id", name: "Same", provider: .ollama, capabilities: [])

        XCTAssertNotEqual(local, ollama)
        XCTAssertEqual(Set([local, ollama]).count, 2)
        XCTAssertNil(registry.model(id: "same-id", provider: .local))
    }

    func testCatalogCellsResolveToExactRegistryRoutes() {
        let registry = ModelRegistry(defaults: defaults, providerRegistry: .bundledCatalogRegistry())
        let selections = ProviderRegistry.shared.modelFamilies().flatMap { family in
            ProviderRegistry.shared.modelFamilyCells(familyID: family.id).compactMap(\.selection)
        }

        XCTAssertFalse(selections.isEmpty)
        for selection in selections {
            let model = registry.model(for: selection)
            XCTAssertEqual(model?.id, selection.modelID)
            XCTAssertEqual(model?.provider.harnName, selection.provider)
        }
    }

    func testProviderMenuShowsOnlyProvidersWithModels() {
        let registry = ModelRegistry(defaults: defaults, providerRegistry: .bundledCatalogRegistry())

        XCTAssertTrue(registry.modelProviders.contains(.anthropic))
        XCTAssertTrue(registry.modelProviders.contains(.openai))
        XCTAssertTrue(registry.modelProviders.contains(.ollama))
        XCTAssertTrue(registry.modelProviders.allSatisfy { !registry.modelsForProvider($0).isEmpty })
    }

    func testInvalidStoredProviderCombinationRepairsOnStartup() throws {
        try persistShared(provider: "openai", modelID: "devstral-small-2:24b")

        let registry = ModelRegistry(defaults: defaults, providerRegistry: .bundledCatalogRegistry(), modelSelectionPath: modelSelectionPath)

        XCTAssertEqual(registry.selectedProvider, .openai)
        XCTAssertEqual(registry.selectedModel.provider, .openai)
        XCTAssertEqual(registry.selectedModelId, registry.selectedModel.id)
    }

    func testInvalidSharedSelectionFallsBackToAutomatic() throws {
        try Data(#"{"modelSelection":{"provider":"ollama"}}"#.utf8)
            .write(to: URL(fileURLWithPath: modelSelectionPath))

        let registry = ModelRegistry(defaults: defaults, providerRegistry: .bundledCatalogRegistry(), modelSelectionPath: modelSelectionPath)

        XCTAssertEqual(registry.selectionPreference, .automatic)
    }

    private func persistShared(provider: String, modelID: String, reasoningEffort: String? = nil) throws {
        let shared = try XCTUnwrap(ModelSelectionSettings(
            provider: provider, modelID: modelID, preference: .user, reasoningEffort: reasoningEffort
        ))
        try ModelSelectionSettings.persist(shared, path: modelSelectionPath)
    }

    private func sharedSelection() -> ModelSelectionSettings? {
        guard case .value(let selection) = ModelSelectionSettings.load(path: modelSelectionPath) else {
            return nil
        }
        return selection
    }
}
