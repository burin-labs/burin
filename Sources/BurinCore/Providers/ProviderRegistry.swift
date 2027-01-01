//
//  ProviderRegistry.swift
//  BurinCore
//
//  Swift adapter over Harn's generated provider/model catalog.
//  Harn owns provider normalization and emits the generated catalog contract;
//  BurinCore keeps this thin registry so Swift frontends, host glue, and cost
//  tracking can read the same provider/model view without parsing Harn internals.
//

import Foundation
import TOMLDecoder

public final class ProviderRegistry: @unchecked Sendable {

    public static let shared = ProviderRegistry()

    /// A fresh registry built solely from the vendored bundled catalog,
    /// bypassing the process-wide `.shared` singleton.
    ///
    /// `.shared` is mutated at runtime: `HarnVMBridge.refreshProviderRegistryFromRuntime`
    /// replaces its storage with the Harn *runtime* catalog after any pipeline
    /// `start()`. Code that needs the vendored catalog's own contents
    /// deterministically — e.g. catalog-content tests that would otherwise be
    /// poisoned by an earlier pipeline test under a shared-process (non-parallel)
    /// run — must build its own instance instead of reading `.shared`.
    public static func bundledCatalogRegistry() -> ProviderRegistry {
        let loaded = loadBundledCatalog()
        return ProviderRegistry(storage: loaded.storage, catalogLoadError: loaded.error)
    }

    public struct Provider: Sendable, Equatable {
        public let name: String
        public let displayName: String
        public let icon: String?
        public let classification: String
        public let baseURL: String?
        public let baseURLEnvKey: String?
        public let regionEnvKey: String?
        public let regions: [String: EndpointRegion]
        public let authStyle: String?
        public let authHeader: String?
        public let authRequired: Bool
        public let authEnvKeys: [String]
        /// Independent inputs read by the provider's SDK credential chain.
        /// These are not alternatives for a single API key.
        public let credentialEnvKeys: [String]
        public let extraHeaders: [String: String]
        public let healthcheck: Healthcheck?
        public let rateLimits: RateLimits?
        public let performance: ServingPerformance?
        /// What this provider's own published terms say it does with API
        /// traffic, carried through from the Harn catalog rather than
        /// restated by Burin. `nil` means nobody has researched the provider,
        /// which is a weaker claim than "it does not train".
        public let dataHandling: DataHandling?
        public let protocols: [String]
        public let features: [String]
        public let caveats: [String]

        public var requiresAPIKey: Bool {
            authRequired && !authEnvKeys.isEmpty
        }

        /// Names withheld from ordinary child processes and diagnostics.
        /// SDK credential validity remains the provider runtime's decision.
        public var credentialEnvironmentKeys: Set<String> {
            Set(authEnvKeys).union(credentialEnvKeys)
        }

        public func resolvedBaseURL(environment: [String: String]) -> String? {
            if let key = baseURLEnvKey,
               let override = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !override.isEmpty {
                return override
            }
            if let key = regionEnvKey,
               let region = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !region.isEmpty {
                return regions[region]?.baseURL ?? regions[region.lowercased()]?.baseURL ?? baseURL
            }
            return baseURL
        }
    }

    public struct EndpointRegion: Sendable, Equatable {
        public let id: String
        public let baseURL: String
        public let label: String?
        public let sourceURL: String?
        public let lastVerified: String?
        public let notes: String?
    }

    public typealias Healthcheck = HarnProviderHealthcheck

    public typealias Alias = HarnCatalogAlias

    public typealias Variant = HarnCatalogVariant

    public struct ResolvedModel: Sendable, Equatable {
        public let modelID: String
        public let provider: String
        public let alias: String?
        public let toolFormat: String?
    }

    /// Per-model pricing (USD per million tokens). `cacheReadPerMTok` and
    /// `cacheWritePerMTok` only apply to providers that charge separately
    /// for prompt-cache reads/writes.
    public typealias Pricing = HarnModelPricing

    /// Accelerated-serving ("fast mode") tier metadata, derived from the
    /// `id == "fast"` entry of the Harn catalog's `serving_tiers` array
    /// (schema v3). Off by default: its presence only *describes* that the
    /// provider offers a faster, premium-priced serving path running the
    /// same weights (Anthropic `speed = "fast"`, OpenAI `service_tier`).
    /// `pricing` is the premium rate charged while the tier is active.
    public struct FastMode: Sendable, Equatable {
        /// Request field that opts into the tier ("speed", "service_tier").
        public let param: String
        /// Value to send on `param` (for example, "fast").
        public let value: String
        /// Provider beta/feature header required to use the tier, if any.
        public let betaHeader: String?
        /// Output-tokens-per-second speedup vs standard serving.
        public let otpsSpeedup: Double?
        /// Lifecycle: "ga" | "research_preview" | "deprecated".
        public let status: String?
        /// Premium pricing charged while the fast tier is active.
        ///
        /// The catalog states this only for rows that carry an explicit block.
        /// Most rows state `costMultiplier` instead, so read `effectivePricing`
        /// rather than this field to price a fast-tier call.
        public let pricing: Pricing?
        /// What the fast tier multiplies the standard rate by.
        public let costMultiplier: Double?
        public let note: String?

        public init(
            param: String,
            value: String,
            betaHeader: String? = nil,
            otpsSpeedup: Double? = nil,
            status: String? = nil,
            pricing: Pricing? = nil,
            costMultiplier: Double? = nil,
            note: String? = nil
        ) {
            self.param = param
            self.value = value
            self.betaHeader = betaHeader
            self.otpsSpeedup = otpsSpeedup
            self.status = status
            self.pricing = pricing
            self.costMultiplier = costMultiplier
            self.note = note
        }

        /// Fast mode is usable unless its lifecycle is `deprecated`.
        public var isAvailable: Bool { status != "deprecated" }
    }

    /// Display metadata for one entry in the [models] catalog section.
    public struct ModelEntry: Sendable, Equatable {
        public let id: String
        public let name: String
        public let displayName: String
        public let blurb: String?
        public let provider: String
        public let contextWindow: Int
        public let runtimeContextWindow: Int?
        public let streamTimeout: Double?
        public let rateLimits: RateLimits?
        public let performance: ServingPerformance?
        public let capabilities: [String]
        public let pricing: Pricing?
        public let deprecationStatus: String
        public let deprecationNote: String?
        public let availability: String
        public let qualityTags: [String]
        public let family: String
        public let lineage: String
        public let complementaryWith: [String]
        public let avoidAsReviewerFor: [String]
        /// Popular-consensus tier: one of `small`, `mid`, `frontier`, or
        /// `reasoning`. Empty string for catalog rows that don't declare a tier.
        public let tier: String
        /// True when the model weights are downloadable / self-hostable;
        /// false for closed-weight; nil when the catalog does not classify it.
        public let openWeight: Bool?
        /// Workload-shaped strength tags (`coding`, `summarization`,
        /// `long_context`, `tool_use`, `reasoning`, `vision`, `speed`,
        /// `cheap`, `agentic`). Empty when no claim is made.
        public let strengths: [String]
        /// Public benchmark numbers keyed by `snake_case` identifier
        /// (`swe_bench_verified`, `swe_bench_pro`, `aa_intelligence_index`).
        /// Empty dict when the row carries no benchmarks.
        public let benchmarks: [String: Double]
        /// Catalog id of the model that supersedes this (deprecated) row,
        /// when the catalog declares a structured `superseded_by` pointer.
        /// nil when the row has no declared replacement.
        public let deprecationSupersededBy: String?
        /// Accelerated-serving ("fast mode") tier, derived from the catalog's
        /// `serving_tiers` entry with `id == "fast"`; nil for models with no
        /// faster serving path. Off by default — metadata only.
        public let fastMode: FastMode?
        /// Preferred tool-call channel from `tool_support.preferred_format`.
        public let toolPreferredFormat: String?
        /// Whether the model can carry provider-native tool calls.
        public let toolSupportsNative: Bool
        /// Whether the model can carry tool calls on the `text` channel
        /// (`tool_support.text`); the fallback when `native` is unreliable.
        public let toolSupportsText: Bool
        /// Empirical tool-channel reliability verdict from `tool_support.parity`
        /// (e.g. `native_unreliable`, #2952). Read by smart-escalation ranking
        /// to avoid trusting `native` for unreliable tool-callers (#2962).
        public let toolFormatReliability: String?
        /// Exact effort values accepted by the owning provider/model contract.
        public let reasoningEffortLevels: [String]
        /// Shared logical identity across served routes (managed failover).
        public let logicalModel: String?

        public var effectiveContextWindow: Int {
            runtimeContextWindow ?? contextWindow
        }

        public var observedOutputTokensPerSec: Double? {
            performance?.outputTokensPerSec
        }

        public var isDeprecated: Bool {
            deprecationStatus == "deprecated"
        }

        /// True when this model advertises a usable (non-deprecated)
        /// fast-mode tier.
        public var supportsFastMode: Bool { fastMode?.isAvailable ?? false }

        /// Top public benchmark score (across whichever benchmark keys
        /// are populated) — useful for sort-by-quality model pickers.
        /// Returns nil for catalog rows with no benchmarks.
        public var topBenchmarkScore: Double? {
            benchmarks.values.max()
        }

        /// True when this row claims a specific workload strength.
        public func claimsStrength(_ tag: String) -> Bool {
            strengths.contains(tag)
        }
    }

    public enum RefreshError: Error, LocalizedError, Equatable {
        case emptyCatalog
        case invalidEncoding

        public var errorDescription: String? {
            switch self {
            case .emptyCatalog:
                return "provider catalog refresh returned no providers or models"
            case .invalidEncoding:
                return "provider catalog refresh returned invalid UTF-8"
            }
        }
    }

    let storage: MutexBox<Storage>
    private let catalogLoadErrorBox: MutexBox<CatalogLoadError?>
    private static let catalogLogger = BurinLogger(
        subsystem: "com.burin.core",
        category: "provider-catalog"
    )

    /// Why the bundled catalog failed to load, if it did. Cleared by a
    /// successful `refresh` from a runtime catalog.
    public var catalogLoadError: CatalogLoadError? {
        catalogLoadErrorBox.withLock { $0 }
    }

    public convenience init(tomlContent: String) {
        self.init(storage: Self.parse(toml: tomlContent))
    }

    init(storage: Storage, catalogLoadError: CatalogLoadError? = nil) {
        self.storage = MutexBox(initialState: storage)
        self.catalogLoadErrorBox = MutexBox(initialState: catalogLoadError)
        if let catalogLoadError {
            Self.catalogLogger.error("\(catalogLoadError.diagnostic)")
        }
    }

    private convenience init() {
        let loaded = Self.loadBundledCatalog()
        var initial = loaded.storage
        // Bundled metadata supports display and credential-name discovery.
        // Automatic choice waits for Harn's effective runtime catalog.
        initial.defaultSelectionPolicy = nil
        self.init(storage: initial, catalogLoadError: loaded.error)
    }

    /// Every Harn start sends the whole catalog, nearly always the one already
    /// here. Only a different one replaces it and is announced.
    public func refresh(catalogJSON data: Data) throws {
        guard withStorage({ $0.catalogJSON != data }) else { return }
        let refreshed = try Self.effectiveStorage(catalogJSON: data)
        installEffectiveStorage(refreshed)
    }

    public static let catalogDidChange = Notification.Name("BurinProviderCatalogDidChange")

    func installEffectiveStorage(_ refreshed: Storage, onlyIfUninitialized: Bool = false) {
        let installed = storage.withLock { current -> Bool in
            if onlyIfUninitialized, current.defaultSelectionPolicy != nil { return false }
            current = refreshed
            return true
        }
        guard installed else { return }
        catalogLoadErrorBox.withLock { $0 = nil }
        NotificationCenter.default.post(name: Self.catalogDidChange, object: self)
    }

    static func effectiveStorage(catalogJSON data: Data) throws -> Storage {
        let catalog = try JSONDecoder().decode(HarnProviderCatalog.self, from: data)
        guard !catalog.providers.isEmpty, !catalog.models.isEmpty else {
            throw RefreshError.emptyCatalog
        }
        guard let json = String(data: data, encoding: .utf8) else {
            throw RefreshError.invalidEncoding
        }
        let policy = try HostCoreDefaults(catalogJSON: json)
        var refreshed = Self.storage(from: catalog)
        refreshed.defaultSelectionPolicy = policy
        refreshed.catalogJSON = data
        refreshed.hostedCredentialSets = try HostCoreDefaults.hostedCredentialSets(catalogJSON: json)
        return refreshed
    }

    public func refresh(catalogJSON string: String) throws {
        try refresh(catalogJSON: Data(string.utf8))
    }

    func resetToBundledCatalog() {
        let bundled = Self.loadBundledCatalog()
        storage.withLock { current in
            current = bundled.storage
        }
        catalogLoadErrorBox.withLock { current in
            current = bundled.error
        }
    }

    func withStorage<T>(_ body: (Storage) throws -> T) rethrows -> T {
        try storage.withLock { current in
            try body(current)
        }
    }

    // MARK: - Public accessors

    public func providers() -> [Provider] {
        withStorage(\.providers)
    }

    /// Hosted provider id to every credential name that unlocks it.
    public func hostedCredentialSets() -> [String: [String]] {
        withStorage(\.hostedCredentialSets)
    }

    public func provider(named name: String) -> Provider? {
        let key = name.lowercased()
        return withStorage { storage in
            storage.providers.first { $0.name.lowercased() == key }
        }
    }

    public func aliases() -> [Alias] {
        withStorage(\.aliases)
    }

    public func alias(named name: String) -> Alias? {
        let key = name.lowercased()
        return withStorage { storage in
            storage.aliases.first { $0.name.lowercased() == key }
        }
    }

    public func variants() -> [Variant] {
        withStorage(\.variants)
    }

    public func variant(named name: String) -> Variant? {
        let key = name.lowercased()
        return withStorage { storage in
            storage.variants.first { $0.id.lowercased() == key }
        }
    }

    public func knownModelNames() -> [String] {
        withStorage { storage in
            storage.aliases.map(\.name).sorted()
        }
    }

    /// Model catalog entries (display name, context window, capabilities) for
    /// every entry in the generated Harn provider catalog.
    public func modelCatalog() -> [ModelEntry] {
        withStorage(\.models)
    }

    public func modelEntry(id: String) -> ModelEntry? {
        withStorage { storage in
            storage.models.first { $0.id == id }
        }
    }

    /// Returns the exact provider route for model identifiers that appear in
    /// more than one catalog backend.
    public func modelEntry(id: String, provider: String) -> ModelEntry? {
        withStorage { storage in
            storage.models.first { $0.id == id && $0.provider == provider }
        }
    }

    /// Whether Burin should enable Harn's generic `thinking: true` option by
    /// default for this selected model. Prefers explicit model-catalog
    /// capability flags. Model-family policy belongs in the generated catalog,
    /// never in host-side identifier matching.
    public func thinkingEnabledByDefault(modelID: String) -> Bool {
        let resolved = resolve(modelID: modelID)
        let canonicalID = resolved?.modelID ?? modelID
        let capabilityNames = Set(modelEntry(id: canonicalID)?.capabilities ?? [])
        if capabilityNames.contains("thinking")
            || capabilityNames.contains("extended_thinking")
            || capabilityNames.contains("adaptive_thinking") {
            return true
        }
        return false
    }

    /// Pricing for a specific model ID, or nil for unbilled models
    /// (Ollama, local vLLM, any catalog entry without a `pricing` table).
    public func pricing(for modelID: String) -> Pricing? {
        modelEntry(id: modelID)?.pricing
    }

    /// Ordered list of user-facing aliases for a given provider. Used by
    /// `--help` text in the CLI and the eval runner so catalog aliases
    /// automatically surface everywhere.
    public func userFacingAliases(provider: String) -> [Alias] {
        let key = provider.lowercased()
        return withStorage { storage in
            storage.aliases
                .filter { $0.provider.lowercased() == key }
                .sorted { $0.name < $1.name }
        }
    }

    /// Default QC (quality-check / repair pass) model for a provider.
    /// Falls back to nil if the provider isn't listed in [qc_defaults].
    /// The `BURIN_QC_MODEL` env override is applied by the caller.
    public func qcDefaultModel(provider: String) -> String? {
        withStorage { storage in
            storage.qcDefaults[provider.lowercased()]
        }
    }

    /// Catalog-owned default model, matching the Rust TUI/headless order:
    /// the sole measured automatic variant, then `local`, then local-provider
    /// `qc_defaults` for legacy catalogs without variants.
    public func defaultModel() async throws -> ResolvedModel? {
        try await defaultModel(for: .catalog)
    }

    /// Best Anthropic frontier model for automatic escalation: prefers
    /// Opus > Sonnet > Haiku, and within a family prefers the highest
    /// generation (e.g. 4.7 > 4.6 > 4). Returns a canonical model ID or
    /// nil if the catalog has no Anthropic entries.
    ///
    /// Replaces the hardcoded Anthropic fallback the (now Harn-owned)
    /// smart-escalation selector used to carry.
    public func bestAnthropicFrontierModel() -> String? {
        let anthropic = withStorage { storage in
            storage.models.filter { $0.provider.lowercased() == "anthropic" }
        }
        guard !anthropic.isEmpty else { return nil }
        // Score by (family rank, generation, model id for stable tiebreak).
        struct AnthropicRank: Comparable {
            let familyRank: Int
            let generation: Double
            let id: String
            static func < (lhs: AnthropicRank, rhs: AnthropicRank) -> Bool {
                if lhs.familyRank != rhs.familyRank { return lhs.familyRank < rhs.familyRank }
                if lhs.generation != rhs.generation { return lhs.generation < rhs.generation }
                return lhs.id < rhs.id
            }
        }
        let scored = anthropic.map { entry -> AnthropicRank in
            let id = entry.id
            let familyRank: Int
            if id.contains("opus") {
                familyRank = 3
            } else if id.contains("sonnet") {
                familyRank = 2
            } else if id.contains("haiku") {
                familyRank = 1
            } else {
                familyRank = 0
            }
            return AnthropicRank(
                familyRank: familyRank,
                generation: Self.claudeGeneration(in: id) ?? 0.0,
                id: id
            )
        }
        return scored.max()?.id
    }

    /// Extract the numeric generation (e.g. 4.7) from a Claude model ID
    /// like `claude-opus-4-7` or `claude-haiku-4-5-20251001`. Returns nil
    /// for inputs that don't match the Claude naming convention.
    static func claudeGeneration(in modelID: String) -> Double? {
        guard modelID.hasPrefix("claude-") else { return nil }
        // Strip leading `claude-<family>-` prefix.
        // fable/mythos are the Mythos-class tier above Opus. Without them the
        // family strip leaves a non-numeric head and the generation reads as
        // nil, so every generation-gated behaviour silently skipped them.
        let families = ["opus-", "sonnet-", "haiku-", "fable-", "mythos-"]
        var rest = modelID.dropFirst("claude-".count)
        for family in families where rest.hasPrefix(family) {
            rest = rest.dropFirst(family.count)
            break
        }
        // `rest` now looks like "4-7", "4-6", "4-20250514", "4-5-20251001",
        // or "3-5-20241022". Take the first two dash-separated components.
        let parts = rest.split(separator: "-")
        guard let majorStr = parts.first, let major = Double(majorStr) else { return nil }
        if parts.count >= 2, let minor = Double(parts[1]), minor < 10 {
            return major + minor / 10.0
        }
        return major
    }

    /// Convenience: build BurinCore LLMModel values from the catalog so
    /// frontends can populate pickers without parsing Harn artifacts directly.
    public func llmModels() -> [LLMModel] {
        withStorage { storage in
            storage.models.compactMap { entry in
                guard let providerType = LLMProviderType.fromRegistryName(entry.provider) else {
                    return nil
                }
                var caps = Set<ModelCapability>()
                for capString in entry.capabilities {
                    if let cap = ModelCapability(rawValue: capString) {
                        caps.insert(cap)
                    }
                }
                return LLMModel(
                    id: entry.id,
                    name: entry.name,
                    displayName: entry.displayName,
                    provider: providerType,
                    capabilities: caps,
                    contextWindow: entry.contextWindow,
                    runtimeContextWindow: entry.runtimeContextWindow,
                    streamTimeout: entry.streamTimeout
                )
            }
        }
    }

    /// Resolve an input string (alias or raw model ID) to a concrete model and
    /// provider. Tries alias lookup first, then pattern-based inference rules,
    /// then returns nil if nothing matches.
    public func resolve(modelID: String) -> ResolvedModel? {
        let key = modelID.lowercased()
        if let variant = withStorage({ storage in
            storage.variants.first { $0.id.lowercased() == key }
        }) {
            return withStorage { storage in
                storage.resolved(
                    provider: variant.provider,
                    modelID: variant.modelID,
                    alias: variant.id
                )
            }
        }
        if let alias = alias(named: modelID) {
            return withStorage { storage in
                storage.resolved(
                    provider: alias.provider,
                    modelID: alias.modelID,
                    alias: alias.name,
                    toolFormatOverride: alias.toolFormat
                )
            }
        }
        if let model = modelEntry(id: modelID) {
            return withStorage { storage in
                storage.resolved(provider: model.provider, modelID: model.id, alias: nil)
            }
        }
        if let provider = Self.inferProviderFromModelID(modelID) {
            return ResolvedModel(modelID: modelID, provider: provider, alias: nil, toolFormat: nil)
        }
        return nil
    }

    /// Check whether an API key is available for a named provider. `env` is
    /// the effective environment (process env merged with any .env file).
    /// Providers without an API-key requirement return true. SDK credential
    /// chains are resolved by Harn at request time, not validated here.
    public func hasAPIKey(for providerName: String, env: [String: String]) -> Bool {
        guard let provider = provider(named: providerName) else {
            return providerName.lowercased() == "ollama"
        }
        if !provider.requiresAPIKey { return true }
        for key in provider.authEnvKeys {
            if let value = env[key], !value.isEmpty { return true }
        }
        return false
    }

}

// MARK: - Generated catalog and overlay loading

extension ProviderRegistry {

    /// The generated Harn catalog ships as a bundled JSON resource (the same
    /// artifact the Rust TUI reads from disk) rather than an embedded Swift
    /// string, so the data is vendored exactly once.
    static func bundledCatalogData() -> Data? {
        switch bundledCatalogLoad() {
        case .success(let data):
            return data
        case .failure:
            return nil
        }
    }

    static func storage(from catalog: HarnProviderCatalog) -> Storage {
        let providers = catalog.providers.map(provider(from:))
        let aliases = catalog.aliases
        let variants = catalog.variants
        let models = catalog.models.map(modelEntry(from:))
        let families = catalog.families
        return Storage(
            providers: providers.sorted { $0.name < $1.name },
            aliases: aliases.sorted { $0.name < $1.name },
            variants: variants,
            models: models.sorted { $0.id < $1.id },
            families: families,
            qcDefaults: catalog.qcDefaults
        )
    }

    private static func provider(from provider: HarnCatalogProvider) -> Provider {
        Provider(
            name: provider.id,
            displayName: provider.displayName,
            icon: provider.icon,
            classification: provider.classification,
            baseURL: provider.endpoint.baseURL,
            baseURLEnvKey: provider.endpoint.baseURLEnv,
            regionEnvKey: provider.endpoint.regionEnv,
            regions: endpointRegions(from: provider.endpoint.regions ?? [:]),
            authStyle: provider.auth.style,
            authHeader: provider.auth.header,
            authRequired: provider.auth.required,
            authEnvKeys: provider.auth.env,
            credentialEnvKeys: provider.auth.credentialEnv ?? [],
            extraHeaders: provider.extraHeaders ?? [:],
            healthcheck: provider.healthcheck,
            rateLimits: provider.rateLimits,
            performance: provider.performance.map(servingPerformance(from:)),
            dataHandling: provider.dataControls,
            protocols: provider.protocols,
            features: provider.features,
            caveats: provider.caveats
        )
    }

    private static func endpointRegions(
        from regions: [String: HarnProviderEndpointRegion]
    ) -> [String: EndpointRegion] {
        regions.reduce(into: [:]) { partial, element in
            let (id, region) = element
            partial[id] = EndpointRegion(
                id: id,
                baseURL: region.baseURL,
                label: region.label,
                sourceURL: region.sourceURL,
                lastVerified: region.lastVerified,
                notes: region.notes
            )
        }
    }

    private static func modelEntry(from model: HarnCatalogModel) -> ModelEntry {
        ModelEntry(
            id: model.id,
            name: model.name,
            displayName: model.displayName,
            blurb: model.blurb,
            provider: model.provider,
            contextWindow: model.contextWindow,
            runtimeContextWindow: model.runtimeContextWindow,
            streamTimeout: model.streamTimeout,
            rateLimits: model.rateLimits,
            performance: model.performance.map(servingPerformance(from:)),
            capabilities: capabilityTags(for: model),
            pricing: model.pricing,
            deprecationStatus: model.deprecation.status,
            deprecationNote: model.deprecation.note,
            availability: model.availability,
            qualityTags: model.qualityTags,
            family: model.family,
            lineage: model.lineage,
            complementaryWith: model.complementaryWith,
            avoidAsReviewerFor: model.avoidAsReviewerFor,
            tier: model.tier,
            openWeight: model.openWeight,
            strengths: model.strengths,
            benchmarks: model.benchmarks,
            deprecationSupersededBy: model.deprecation.supersededBy,
            fastMode: fastMode(from: model.servingTiers),
            toolPreferredFormat: model.toolSupport.preferredFormat,
            toolSupportsNative: model.toolSupport.native,
            toolSupportsText: model.toolSupport.text,
            toolFormatReliability: model.toolSupport.parity,
            reasoningEffortLevels: model.reasoning.effortLevels,
            logicalModel: model.logicalModel
        )
    }

    /// Derive Burin's `FastMode` from the catalog's general `serving_tiers`
    /// array (schema v3). Burin only surfaces the accelerated "fast" tier: it
    /// picks the tier whose `id == "fast"`, if any. A fast tier without a
    /// `request` block cannot be opted into, so it maps to `nil`.
    private static func fastMode(from tiers: [HarnModelServingTier]) -> FastMode? {
        guard let tier = tiers.first(where: { $0.id == "fast" }),
              let request = tier.request
        else {
            return nil
        }
        return FastMode(
            param: request.param,
            value: request.value,
            betaHeader: request.betaHeader,
            otpsSpeedup: tier.otpsSpeedup,
            status: tier.status,
            pricing: tier.pricing,
            costMultiplier: tier.costMultiplier,
            note: tier.note
        )
    }

    private static func capabilityTags(for model: HarnCatalogModel) -> [String] {
        var tags = Set(model.capabilityTags.filter {
            !["thinking", "extended_thinking", "adaptive_thinking"].contains($0)
        })
        if model.toolSupport.native || model.toolSupport.text {
            tags.insert("tools")
        }
        if model.modalities.input.contains("image") {
            tags.insert("vision")
        }
        if model.promptCache {
            tags.insert("prompt_caching")
        }
        if !model.reasoning.modes.isEmpty || model.reasoning.preserveThinking {
            tags.insert("thinking")
        }
        if model.reasoning.modes.contains("enabled") {
            tags.insert("extended_thinking")
        }
        if model.reasoning.modes.contains("adaptive") {
            tags.insert("adaptive_thinking")
        }
        if model.structuredOutput != "none" {
            tags.insert("structured_output")
        }
        if !model.toolSupport.toolSearch.isEmpty {
            tags.insert("tool_search")
        }
        return tags.sorted()
    }
}

// MARK: - Inference fallback

extension ProviderRegistry {

    /// Pattern-based inference when an input isn't a known alias. Kept as a
    /// last-resort compatibility path for direct model IDs and local server
    /// selectors that are intentionally not all listed as aliases. Returns only
    /// real provider ids (nil when unrecognizable), so it is the single source
    /// of truth for both routing (`resolve`) and telemetry display
    /// (`LLMCallMetadata`); callers apply their own default for the nil case.
    static func inferProviderFromModelID(_ modelID: String) -> String? {
        if modelID.hasPrefix("local:") { return "local" }
        if modelID.hasPrefix("claude-") { return "anthropic" }
        if modelID.lowercased().hasPrefix("or-") { return "openrouter" }
        if modelID.hasPrefix("gpt-") || modelID.hasPrefix("o1") || modelID.hasPrefix("o3") {
            return "openai"
        }
        if modelID.hasPrefix("ollama:") { return "ollama" }
        if modelID.contains("/") {
            let org = modelID.components(separatedBy: "/").first ?? ""
            if org.first?.isUppercase == true { return "huggingface" }
            return "openrouter"
        }
        if modelID.contains(":") { return "ollama" }
        return nil
    }
}

// MARK: - Storage

extension ProviderRegistry {

    struct Storage {
        let providers: [Provider]
        let aliases: [Alias]
        let variants: [Variant]
        let models: [ModelEntry]
        let families: [ModelFamily]
        let qcDefaults: [String: String]
        var defaultSelectionPolicy: HostCoreDefaults?
        /// Hosted provider id to every credential name that unlocks it, from the
        /// shared first-run rule in the host core.
        var hostedCredentialSets: [String: [String]] = [:]
        var catalogInitialization: Task<Void, Error>?
        /// The runtime catalog this was read from. Nil for the bundled one.
        var catalogJSON: Data?

        func resolved(
            provider: String,
            modelID: String,
            alias: String?,
            toolFormatOverride: String? = nil
        ) -> ResolvedModel {
            let entry = model(provider: provider, modelID: modelID)
            return ResolvedModel(
                modelID: modelID,
                provider: provider,
                alias: alias,
                toolFormat: Self.nonEmpty(toolFormatOverride) ?? Self.toolFormat(for: entry)
            )
        }

        func resolvedVariant(id: String) -> ResolvedModel? {
            guard let variant = variants.first(where: { $0.id == id }),
                  model(provider: variant.provider, modelID: variant.modelID) != nil else {
                return nil
            }
            return resolved(provider: variant.provider, modelID: variant.modelID, alias: variant.id)
        }

        private func model(provider: String, modelID: String) -> ModelEntry? {
            models.first { $0.provider == provider && $0.id == modelID }
        }

        private static func toolFormat(for model: ModelEntry?) -> String? {
            guard let model else { return nil }
            if let preferred = nonEmpty(model.toolPreferredFormat) {
                return preferred
            }
            if model.toolSupportsNative {
                return "native"
            }
            if model.toolSupportsText {
                return "json"
            }
            return nil
        }

        private static func nonEmpty(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }

    }
}

public extension HarnModelPricing {
    init(
        inputPerMTok: Double,
        outputPerMTok: Double,
        cacheReadPerMTok: Double? = nil,
        cacheWritePerMTok: Double? = nil
    ) {
        self.init(
            cacheReadPerMTok: cacheReadPerMTok,
            cacheWrite1hPerMTok: nil,
            cacheWritePerMTok: cacheWritePerMTok,
            hostedToolFees: nil,
            inputPerMTok: inputPerMTok,
            inputTokenBands: nil,
            modalityRates: nil,
            outputPerMTok: outputPerMTok,
            promotions: nil,
            schedules: nil
        )
    }
}
