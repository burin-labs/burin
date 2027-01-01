//
//  LLMProvider.swift
//  burin
//
//  Model registry and provider type extensions for the IDE.
//  Actual LLM calls are handled by the Harn VM — this file provides
//  model selection, registry, and UI helpers. Model metadata comes from
//  BurinCore.ProviderRegistry, backed by Harn's generated provider catalog.
//

import Combine
import Foundation
import BurinCore

// MARK: - IDE Extensions for LLMProviderType

extension LLMProviderType {
    /// SF Symbol name from the provider catalog. Falls back to a hardcoded
    /// default so the UI never shows an empty icon if the registry fails.
    var iconName: String {
        if let provider = ProviderRegistry.shared.provider(named: harnName),
           let icon = provider.icon {
            return icon
        }
        switch self {
        case .anthropic: return "brain.head.profile"
        case .openai: return "sparkle"
        case .huggingface: return "arrow.triangle.branch"
        case .openrouter: return "globe"
        case .vercelAIGateway: return "network"
        case .together: return "cloud.bolt"
        case .ollama: return "desktopcomputer"
        case .local: return "network"
        case .llamacpp: return "terminal"
        case .dashscope: return "cloud.rainbow.half"
        case .fireworks: return "flame"
        case .mlx: return "applelogo"
        case .moonshot: return "moon.stars"
        case .deepinfra: return "server.rack"
        case .sambanova: return "bolt.horizontal"
        case .baseten, .bedrock, .cerebras, .cohere, .deepseek, .gemini, .groq,
             .inception, .minimax, .mistral, .nvidia, .vertex, .xai, .zai:
            return "cloud"
        }
    }
}

// MARK: - Model Registry

/// A measured local runtime's verdict on one selected model.
struct SelectedLocalModelStatus: Equatable {
    enum Membership: Equatable {
        case installed
        /// Absent, while another supported model is installed.
        case missing
        /// No supported model is installed; `recommended` is the catalog's
        /// local default, the one to download.
        case noSupportedInstalled(recommended: String)
        /// Installed, but not the catalog's recommended local model, which is
        /// named so the person can pull it.
        case installedBelowRecommended(recommended: String)
    }

    let model: LLMModel
    let membership: Membership
}

@MainActor
class ModelRegistry: ObservableObject {
    static let shared = ModelRegistry()

    typealias SelectionPreference = ModelSelectionSettings.Preference

    /// Catalog view that owns every model projection for this registry.
    /// Production uses the process-wide runtime-refreshed registry; tests can
    /// inject a stable snapshot without depending on unrelated pipeline order.
    private let providerRegistry: ProviderRegistry
    private let catalogLoader: @Sendable () async throws -> Void

    /// The UserDefaults instance used for persistence. Tests inject an
    /// isolated suite so parallel runs don't stomp on each other.
    private let userDefaults: UserDefaults

    /// The shared machine-global config path. Production resolves this once at
    /// construction; isolated UserDefaults suites opt out unless a test injects
    /// a temporary path.
    private let modelSelectionPath: String?

    /// Effective route shown in product chrome and consumed by the next turn.
    /// A transient fallback may differ from the persisted preferred selection.
    @Published private(set) var selectedModelId: String
    @Published private(set) var selectedProvider: LLMProviderType
    @Published private(set) var selectionFallbackReason: String?
    @Published private(set) var selectionPreference: SelectionPreference
    @Published private(set) var selectionPersistenceError: String?
    @Published private(set) var selectionRefusal: ModelSelectionRefusal?

    private var preferredModelId: String
    private var preferredProvider: LLMProviderType
    private var catalogObserver: NSObjectProtocol?
    private var selectionRevision: UInt64 = 0
    private var selectionGeneration: UInt64 = 0
    private var selectionTask: Task<Void, Never>?
    private var lastResolvedCatalog: ObjectIdentifier?
    @Published private(set) var isLoadingCatalog = true
    @Published private(set) var catalogSelectionError: String?
    @Published private(set) var installedLocalModel: LLMModel?
    /// Each provider's catalog default, read from the host core on every
    /// catalog pass. Switching provider lands here, never on catalog order,
    /// which lists retired snapshots first.
    private(set) var providerDefaults: [LLMProviderType: LLMModel] = [:]
    @Published private(set) var localModelInventory = ProviderRegistry.LocalModelInventory.unknown
    /// What the measured local runtime says about the selected model, decided by
    /// the host core's membership rule. Keyed by the model it describes, so a
    /// transient fallback never inherits another model's status.
    @Published private(set) var selectedLocalModelStatus: SelectedLocalModelStatus?

    /// An explicit user-selected reasoning effort. `nil` means Harn-owned
    /// automatic policy and remains byte-compatible with the pre-picker path.
    @Published private(set) var selectedReasoningEffort: String?

    /// Which backend to use for open-weight models: .ollama (local) or .openrouter (cloud)
    @Published var openWeightBackend: LLMProviderType {
        didSet { userDefaults.set(openWeightBackend.rawValue, forKey: "burin_openWeightBackend") }
    }

    /// Models loaded from BurinCore.ProviderRegistry. Single source of truth
    /// for the IDE model catalog.
    @Published private(set) var builtInModels: [LLMModel] {
        didSet { cachedModels = nil }
    }

    /// The catalog plus the local server's models. Views ask for the selected
    /// model several times per redraw, and building this decodes settings.
    private var cachedModels: [LLMModel]?
    /// Where the selected model would run from each project, and the model that
    /// was worked out for. A project's own `.env` can hold the deciding key.
    private var cachedRoutes: [String?: (model: LLMModel, route: HarnLLMEnvironment.Route)] = [:]
    private var projectFiles: [String: (file: WatchedEnvFile, changes: AnyCancellable)] = [:]
    private var settingsObservers: Set<AnyCancellable> = []
    /// Can hold the key that decides the route.
    private let credentialFile: WatchedEnvFile?

    static func loadModelsFromConfig(registry: ProviderRegistry = .shared) -> [LLMModel] {
        registry.llmModels()
    }

    var selectedModel: LLMModel {
        resolvedSelectedModel()
    }

    func modelsForProvider(_ provider: LLMProviderType) -> [LLMModel] {
        switch provider {
        case .local:
            return localModels
        default:
            return builtInModels.filter { $0.provider == provider }
        }
    }

    init(
        defaults: UserDefaults = .standard,
        providerRegistry: ProviderRegistry = .shared,
        modelSelectionPath: String? = nil,
        catalogLoader: (@Sendable () async throws -> Void)? = nil
    ) {
        self.userDefaults = defaults
        self.providerRegistry = providerRegistry
        self.catalogLoader = catalogLoader ?? { try await providerRegistry.prepareDefaultSelection() }
        self.modelSelectionPath = modelSelectionPath
            ?? (defaults === UserDefaults.standard ? ModelSelectionSettings.configPath() : nil)
        let loadedModels = Self.loadModelsFromConfig(registry: providerRegistry)
        self.builtInModels = loadedModels
        let sharedLoad = self.modelSelectionPath.map(ModelSelectionSettings.load(path:)) ?? .absent
        let sharedSelection: ModelSelectionSettings?
        if case .value(let value) = sharedLoad {
            sharedSelection = value
        } else {
            sharedSelection = nil
        }
        // The shared config is the only saved selection. Pre-release builds
        // also kept one in UserDefaults, which outlives BURIN_HOME: reading it
        // put a months-old Claude 3.5 choice into a brand-new home (bc#9355).
        let storedModelId = sharedSelection?.modelID
        let initialModelId = storedModelId ?? Self.unavailableCatalogPlaceholder.id
        self.selectedModelId = initialModelId
        let provider = sharedSelection.flatMap { LLMProviderType.fromRegistryName($0.provider) }
            ?? Self.providerForModelId(initialModelId, in: loadedModels)
            ?? Self.unavailableCatalogPlaceholder.provider
        self.selectedProvider = provider
        self.preferredModelId = initialModelId
        self.preferredProvider = provider
        self.selectionFallbackReason = nil
        self.selectionPreference = sharedSelection?.preference ?? .automatic
        self.selectedReasoningEffort = sharedSelection?.reasoningEffort
        self.selectionPersistenceError = nil
        let backendRaw = defaults.string(forKey: "burin_openWeightBackend") ?? "OpenRouter"
        self.openWeightBackend = LLMProviderType(rawValue: backendRaw) ?? .openrouter
        // Only the app's own registry follows the app's own files.
        self.credentialFile = defaults === UserDefaults.standard
            ? WatchedEnvFile(paths: CredentialPrecedence.defaultDotEnvCandidates(
                environment: ProcessInfo.processInfo.environment,
                projectRoots: CredentialPrecedence.projectRoots(
                    explicit: nil, environment: ProcessInfo.processInfo.environment
                ),
                extraCandidates: [Bundle.main.bundlePath + "/../../.env"]
            ))
            : nil
        if selectionPreference == .user { repairSelectionIfNeeded() }
        observeSettings()
        catalogObserver = NotificationCenter.default.addObserver(
            forName: ProviderRegistry.catalogDidChange, object: providerRegistry, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.installedLocalModel = nil
                self.selectedLocalModelStatus = nil
                self.forgetRoutes()
                self.scheduleSelection()
            }
        }
        scheduleSelection()
    }

    /// Clears what was worked out from settings, and redraws what shows it.
    private func observeSettings() {
        let center = NotificationCenter.default
        // A save must be visible to the caller's next line, so no scheduler.
        center.publisher(for: LocalLLMSettings.didChange, object: userDefaults)
            .merge(with: center.publisher(for: WatchedEnvFile.didChange, object: LocalLLMSettings.environmentFile))
            .sink { [weak self] _ in
                self?.cachedModels = nil
                self?.forgetRoutes()
            }
            .store(in: &settingsObservers)
        let keys = SecretsManager.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher()
        let files = credentialFile.map {
            center.publisher(for: WatchedEnvFile.didChange, object: $0).map { _ in () }.eraseToAnyPublisher()
        } ?? Empty().eraseToAnyPublisher()
        // Keys publish before they change, and one field at a time.
        keys.merge(with: files)
            .debounce(for: .milliseconds(20), scheduler: DispatchQueue.main)
            .sink { [weak self] in
                self?.forgetRoutes()
            }
            .store(in: &settingsObservers)
    }

    /// Open-weight models filtered to the selected backend (+ HuggingFace).
    var openWeightModels: [LLMModel] {
        let providers: [LLMProviderType] = [.huggingface, openWeightBackend]
        return providers.flatMap { modelsForProvider($0) }
    }

    var allModels: [LLMModel] {
        if let cachedModels { return cachedModels }
        var seen = Set<LLMModel>()
        var models: [LLMModel] = []
        for model in builtInModels + localModels where !seen.contains(model) {
            seen.insert(model)
            models.append(model)
        }
        cachedModels = models
        return models
    }

    var modelProviders: [LLMProviderType] {
        LLMProviderType.allCases.filter { !modelsForProvider($0).isEmpty }
    }

    var localModels: [LLMModel] {
        var models = LocalLLMSettings.discoveredLLMModels(userDefaults: userDefaults)
        if let configured = LocalLLMSettings.configuredLLMModel(userDefaults: userDefaults),
           !models.contains(where: { $0.id == configured.id && $0.provider == configured.provider }) {
            models.insert(configured, at: 0)
        }
        return models
    }

    @discardableResult
    func selectModel(_ model: LLMModel, reasoningEffort: String? = nil) -> Bool {
        selectionRefusal = retirementRefusal(for: model)
        guard selectionRefusal == nil else { return false }
        commitPreferredSelection(model, preference: .user, reasoningEffort: reasoningEffort)
        scheduleSelection()
        NotificationCenter.default.post(name: .modelChanged, object: nil)
        return true
    }

    @discardableResult
    func selectCatalogSelection(_ selection: ProviderRegistry.ModelFamilySelection) -> Bool {
        guard let model = model(for: selection) else { return false }
        return selectModel(model, reasoningEffort: selection.reasoningEffort)
    }

    /// Hand model choice back to the catalog default for the current supply and
    /// clear any pinned reasoning effort. A radio cannot be unclicked, so an
    /// explicit pick supersedes Automatic and this is the way back.
    @discardableResult
    func selectAutomatic() async -> Bool {
        selectionPreference = .automatic
        selectedReasoningEffort = nil
        selectionRevision &+= 1
        if preferredModel != nil { persistPreferredSelection() }
        scheduleSelection()
        await waitForSelection()
        return !Task.isCancelled && catalogSelectionError == nil && selectionPreference == .automatic
    }

    func model(for selection: ProviderRegistry.ModelFamilySelection) -> LLMModel? {
        guard let provider = LLMProviderType.fromRegistryName(selection.provider) else { return nil }
        return model(id: selection.modelID, provider: provider)
    }

    func matches(_ selection: ProviderRegistry.ModelFamilySelection) -> Bool {
        guard let provider = LLMProviderType.fromRegistryName(selection.provider) else { return false }
        return selectedProvider == provider
            && selectedModelId == selection.modelID
            && selectedReasoningEffort == selection.reasoningEffort
    }

    @discardableResult
    func selectProvider(_ provider: LLMProviderType) -> Bool {
        let prior = preferredModel ?? selectedModel
        guard let model = providerDefault(for: provider, prior: prior)
            ?? nearestModel(for: prior, provider: provider)
            ?? modelsForProvider(provider).first else { return false }
        return selectModel(model, reasoningEffort: selectedReasoningEffort)
    }

    func model(id: String, provider: LLMProviderType) -> LLMModel? {
        allModels.first { $0.id == id && $0.provider == provider }
    }

    func nearestModel(for model: LLMModel, provider: LLMProviderType) -> LLMModel? {
        let candidates = modelsForProvider(provider).filter { retirementRefusal(for: $0) == nil }
        if let exact = candidates.first(where: { $0.id == model.id }) {
            return exact
        }
        let sourceFamily = catalogEntry(for: model)?.family
        if let sourceFamily,
           !sourceFamily.isEmpty,
           let sameFamily = candidates.first(where: { catalogEntry(for: $0)?.family == sourceFamily }) {
            return sameFamily
        }
        return candidates.first
    }

    func repairSelectionIfNeeded() {
        if let preferredModel {
            selectedProvider = preferredModel.provider
            selectedModelId = preferredModel.id
            selectionFallbackReason = nil
        } else if let first = allModels.first {
            let prior = allModels.first(where: { $0.id == preferredModelId }) ?? first
            let fallback = providerDefault(for: preferredProvider, prior: prior)
                ?? nearestModel(for: prior, provider: preferredProvider)
                ?? modelsForProvider(preferredProvider).first
                ?? first
            selectedProvider = fallback.provider
            selectedModelId = fallback.id
            selectionFallbackReason = "Saved model \(preferredModelId) is unavailable; using \(fallback.name)."
        } else {
            selectedProvider = Self.unavailableCatalogPlaceholder.provider
            selectedModelId = Self.unavailableCatalogPlaceholder.id
            selectionFallbackReason = "The provider catalog is missing or unreadable."
        }
        repairReasoningEffortIfNeeded()
    }

    /// Re-resolve an automatic selection against what a local runtime reports
    /// as installed, so the default never names a model the user would first
    /// have to download when an installed one is usable. `nil` means the
    /// runtime could not be read, which says nothing about what it serves.
    /// Explicit choices remain pinned.
    func reconcileLocalModelInventory(provider: LLMProviderType, installed: [String]?) {
        let inventory = installed.map { ProviderRegistry.LocalModelInventory([provider.harnName: $0]) } ?? .unknown
        guard inventory != localModelInventory else { return }
        localModelInventory = inventory
        installedLocalModel = nil
        selectedLocalModelStatus = nil
        selectionRevision &+= 1
        scheduleSelection()
    }

    private func scheduleSelection() {
        selectionGeneration &+= 1
        selectionTask?.cancel()
        selectionTask = Task { [weak self] in
            guard let self else { return }
            await self.reconcileSelection()
        }
    }

    func waitForSelection() async {
        repeat {
            let generation = selectionGeneration
            if let pending = selectionTask {
                do {
                    try await sharedTaskValue(of: pending)
                } catch {
                    return
                }
            }
            if Task.isCancelled || generation == selectionGeneration { return }
        } while true
    }

    private func isCurrent(revision: UInt64, catalog: ObjectIdentifier?) -> Bool {
        !Task.isCancelled && selectionRevision == revision && providerRegistry.defaultSelectionIdentity == catalog
    }

    /// A pass that ends uncancelled but still loading lost a race with a catalog
    /// swap; retry here, since a waiting turn reads a finished task as settled.
    private func reconcileSelection() async {
        repeat {
            await reconcileSelectionPass()
        } while isLoadingCatalog && !Task.isCancelled
    }

    /// A pass mostly finds what it found before, and every value it publishes
    /// redraws the assistant.
    private func set<Value: Equatable>(_ path: ReferenceWritableKeyPath<ModelRegistry, Value>, to value: Value) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }

    private func reconcileSelectionPass() async {
        let revision = selectionRevision
        set(\.isLoadingCatalog, to: true)
        do {
            try await catalogLoader()
            guard selectionRevision == revision, !Task.isCancelled else { return }
            let identity = providerRegistry.defaultSelectionIdentity
            if lastResolvedCatalog == nil || lastResolvedCatalog != identity {
                builtInModels = Self.loadModelsFromConfig(registry: providerRegistry)
            }
            let defaults = try await readProviderDefaults(from: providerRegistry)
            guard isCurrent(revision: revision, catalog: identity) else { return }
            providerDefaults = defaults
            let inventory = localModelInventory
            let local = try await providerRegistry.defaultModel(for: .local, localInventory: inventory)
            let observed: Bool?
            if let local {
                observed = try await providerRegistry.contains(
                    provider: local.provider, modelID: local.modelID, localInventory: inventory
                )
            } else { observed = nil }
            guard isCurrent(revision: revision, catalog: identity) else { return }
            set(\.installedLocalModel, to: observed == true ? local.flatMap(projectDefaultModel) : nil)
            if selectionPreference == .automatic {
                try await reconcileAutomaticSelection(revision: revision, catalog: identity, local: local)
            }
            let selected = selectedModel
            let selectedInstalled = try await providerRegistry.contains(
                provider: selected.provider.harnName, modelID: selected.id, localInventory: inventory
            )
            let recommended = try await providerRegistry.recommendedLocalModel()
            guard isCurrent(revision: revision, catalog: identity) else { return }
            set(\.selectedLocalModelStatus, to: selectedInstalled.map { installed in
                SelectedLocalModelStatus(
                    model: selected,
                    membership: localMembership(of: selected, installed: installed, local: local, recommended: recommended)
                )
            })
            if !Task.isCancelled {
                set(\.isLoadingCatalog, to: false)
                set(\.catalogSelectionError, to: nil)
                lastResolvedCatalog = identity
            }
        } catch ProviderRegistry.DefaultSelectionError.catalogChanged {
            return
        } catch {
            guard selectionRevision == revision, !Task.isCancelled else { return }
            set(\.isLoadingCatalog, to: false)
            set(\.installedLocalModel, to: nil)
            set(\.selectedLocalModelStatus, to: nil)
            set(\.catalogSelectionError, to: error.localizedDescription)
        }
    }

    private func reconcileAutomaticSelection(
        revision: UInt64, catalog: ObjectIdentifier?, local: ProviderRegistry.ResolvedModel?
    ) async throws {
        // An earlier probe chose this local model from what was installed.
        // Until a runtime is read again, swapping it for another unverified
        // local model only trades one guess for another.
        if localModelInventory == .unknown,
           preferredModel != nil,
           providerRegistry.provider(named: preferredProvider.harnName)?.classification.lowercased() == "local" {
            return
        }
        guard isCurrent(revision: revision, catalog: catalog) else { return }
        guard let resolved = local, let model = projectDefaultModel(resolved) else {
            throw ProviderRegistry.DefaultSelectionError.catalogUnavailable
        }
        guard model.id != preferredModelId || model.provider != preferredProvider else { return }
        commitPreferredSelection(model, preference: .automatic, reasoningEffort: nil, invalidatePendingSelection: false)
        NotificationCenter.default.post(name: .modelChanged, object: nil)
    }

    /// Start each turn from the persisted preference so a prior transient
    /// preflight fallback never becomes the user's new choice.
    @discardableResult
    func beginTurnResolution() async -> Bool {
        if lastResolvedCatalog != providerRegistry.defaultSelectionIdentity || catalogSelectionError != nil {
            scheduleSelection()
        }
        await waitForSelection()
        guard !Task.isCancelled, !isLoadingCatalog, catalogSelectionError == nil else { return false }
        repairSelectionIfNeeded()
        selectionRefusal = retirementRefusal(for: selectedModel)
        return selectionRefusal == nil
    }

    /// Change only the effective route. The preferred selection remains
    /// persisted and will be retried on the next turn.
    func applyFallback(_ model: LLMModel, reason: String) {
        selectedProvider = model.provider
        selectedModelId = model.id
        selectionFallbackReason = reason
        NotificationCenter.default.post(name: .modelChanged, object: nil)
    }

    var selectionOriginLabel: String {
        if selectionFallbackReason != nil { return String(localized: "Fallback") }
        switch selectionPreference {
        case .automatic: return String(localized: "Automatic")
        case .user: return String(localized: "Saved choice")
        }
    }

    var selectedReasoningEffortLabel: String? {
        guard let selectedReasoningEffort = effectiveSelectedReasoningEffort else { return nil }
        let model = selectedModel
        return providerRegistry.modelFamilies()
            .filter { family in
                family.provider == model.provider.harnName
                    && (family.modelID == model.id
                        || family.dimensions
                            .flatMap(\.orderedValues)
                            .contains { $0.modelID == model.id })
            }
            .flatMap(\.dimensions)
            .filter { $0.kind == "reasoning_effort" }
            .flatMap(\.orderedValues)
            .first { $0.value == selectedReasoningEffort }
            .map { CatalogCopyL10n.text($0.label) } ?? selectedReasoningEffort
    }

    var selectedModelDisplayName: String {
        guard let effort = selectedReasoningEffortLabel else { return selectedModel.name }
        return "\(selectedModel.name), \(effort)"
    }

    /// Automatic selection has no model to name until the catalog loads.
    var isAwaitingAutomaticModel: Bool {
        isLoadingCatalog && selectionPreference == .automatic
    }

    var selectedModelStatusName: String {
        if isAwaitingAutomaticModel { return SettingsL10n.Models.loadingModels }
        if catalogSelectionError != nil { return SettingsL10n.Models.modelsUnavailable }
        let model = selectedModel
        let compactName = model.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = compactName.flatMap { $0.isEmpty ? nil : $0 } ?? model.name
        guard let effort = selectedReasoningEffortLabel else { return name }
        return "\(name), \(effort)"
    }

    private func resolvedSelectedModel() -> LLMModel {
        if let model = model(id: selectedModelId, provider: selectedProvider) {
            return model
        }
        if selectionPreference == .automatic { return Self.unavailableCatalogPlaceholder }
        if let first = allModels.first {
            let prior = allModels.first(where: { $0.id == selectedModelId }) ?? first
            return providerDefault(for: selectedProvider, prior: prior)
                ?? nearestModel(for: prior, provider: selectedProvider) ?? first
        }
        return Self.unavailableCatalogPlaceholder
    }

    private static let unavailableCatalogPlaceholder = LLMModel(
        id: "catalog-unavailable",
        name: String(localized: "Catalog unavailable"),
        provider: .openai,
        capabilities: [],
        contextWindow: 1
    )

    private func projectDefaultModel(_ resolved: ProviderRegistry.ResolvedModel) -> LLMModel? {
        guard let provider = LLMProviderType.fromRegistryName(resolved.provider) else { return nil }
        return builtInModels.first { $0.id == resolved.modelID && $0.provider == provider }
    }

    private static func providerForModelId(_ id: String, in models: [LLMModel]) -> LLMProviderType? {
        models.first(where: { $0.id == id })?.provider
    }

    var effectiveSelectedReasoningEffort: String? {
        selectionFallbackReason == nil ? selectedReasoningEffort : nil
    }

    private var preferredModel: LLMModel? {
        model(id: preferredModelId, provider: preferredProvider)
    }

    private func commitPreferredSelection(
        _ model: LLMModel,
        preference: SelectionPreference,
        reasoningEffort: String?,
        invalidatePendingSelection: Bool = true
    ) {
        if invalidatePendingSelection { selectionRevision &+= 1 }
        selectionRefusal = nil
        preferredProvider = model.provider
        preferredModelId = model.id
        selectionPreference = preference
        selectedProvider = model.provider
        selectedModelId = model.id
        selectedReasoningEffort = supportedReasoningEffort(reasoningEffort, for: model)
        selectionFallbackReason = nil
        persistPreferredSelection()
    }

    @discardableResult
    private func persistPreferredSelection() -> Bool {
        guard let modelSelectionPath,
              let selection = ModelSelectionSettings(
                provider: preferredProvider.harnName,
                modelID: preferredModelId,
                preference: selectionPreference,
                reasoningEffort: selectedReasoningEffort
              ) else {
            return false
        }
        do {
            try ModelSelectionSettings.persist(selection, path: modelSelectionPath)
            selectionPersistenceError = nil
            return true
        } catch {
            selectionPersistenceError = error.localizedDescription
            return false
        }
    }

    private func repairReasoningEffortIfNeeded() {
        selectedReasoningEffort = supportedReasoningEffort(
            selectedReasoningEffort,
            for: resolvedSelectedModel()
        )
    }

    private func supportedReasoningEffort(_ effort: String?, for model: LLMModel) -> String? {
        guard let effort = effort?.trimmingCharacters(in: .whitespacesAndNewlines),
              !effort.isEmpty,
              catalogEntry(for: model)?.reasoningEffortLevels.contains(effort) == true else {
            return nil
        }
        return effort
    }

    func catalogEntry(for model: LLMModel) -> ProviderRegistry.ModelEntry? {
        providerRegistry.modelEntry(id: model.id, provider: model.provider.harnName)
    }

    /// Create provider info for the currently selected model.
    func createProviderInfo() -> LLMProviderInfo {
        let model = selectedModel
        return LLMProviderInfo(providerName: model.provider.rawValue, modelId: model.id)
    }
}

extension ModelRegistry {
    private func forgetRoutes() {
        cachedRoutes = [:]
        objectWillChange.send()
    }

    /// Where the selected model would run for a turn in `projectRoot`. For
    /// display: a turn resolves its own.
    func selectedRoute(in projectRoot: String?) -> HarnLLMEnvironment.Route {
        let model = selectedModel
        if let cached = cachedRoutes[projectRoot], cached.model == model { return cached.route }
        if let projectRoot, projectFiles[projectRoot] == nil {
            let file = WatchedEnvFile(paths: [(projectRoot as NSString).appendingPathComponent(".env")])
            let changes = NotificationCenter.default.publisher(for: WatchedEnvFile.didChange, object: file)
                .sink { [weak self] _ in self?.forgetRoutes() }
            projectFiles[projectRoot] = (file, changes)
        }
        let route = HarnLLMEnvironment.route(
            providerName: model.provider.harnName, modelName: model.id, projectRoot: projectRoot
        )
        cachedRoutes[projectRoot] = (model, route)
        return route
    }
}

// MARK: - Local runtime inventory

extension ModelRegistry {
    /// The measured verdict on `model`, or nil when no runtime has been read
    /// for it since it became the selection.
    func localMembership(of model: LLMModel) -> SelectedLocalModelStatus.Membership? {
        guard let status = selectedLocalModelStatus, status.model == model else { return nil }
        return status.membership
    }

    /// Pick `provider` as the user's choice, on a model it reports as
    /// installed: the current preference when it is served, otherwise the
    /// catalog's preferred installed model. Returns false when the runtime
    /// serves no catalog model, leaving the selection untouched.
    @discardableResult
    func selectInstalledModel(provider: LLMProviderType, installed: [String]) async -> Bool {
        let inventory = ProviderRegistry.LocalModelInventory([provider.harnName: installed])
        let revision = selectionRevision
        do {
            try await catalogLoader()
            guard selectionRevision == revision, !Task.isCancelled else { return false }
            builtInModels = Self.loadModelsFromConfig(registry: providerRegistry)
            let identity = providerRegistry.defaultSelectionIdentity
            if preferredProvider == provider {
                let installed = try await providerRegistry.contains(
                    provider: provider.harnName, modelID: preferredModelId, localInventory: inventory
                )
                guard isCurrent(revision: revision, catalog: identity) else { return false }
                if installed == true, let current = preferredModel {
                    return selectModel(current, reasoningEffort: selectedReasoningEffort)
                }
            }
            let resolved = try await providerRegistry.installedDefaultModel(
                provider: provider.harnName, localInventory: inventory
            )
            guard isCurrent(revision: revision, catalog: identity),
                  let resolved, let model = model(id: resolved.modelID, provider: provider) else { return false }
            return selectModel(model)
        } catch {
            if selectionRevision == revision { catalogSelectionError = error.localizedDescription }
            return false
        }
    }
}
