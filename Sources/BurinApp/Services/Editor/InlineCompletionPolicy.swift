//
//  InlineCompletionPolicy.swift
//  burin
//
//  Settings layer for inline completions (issue #774): per-language
//  enable list with smart defaults, latency budget slider, cost cap,
//  replay tape mode, and the trust-graph emission switch. The legacy
//  "disabled languages" string in `CompletionModelSettings` remains the
//  on-disk source of truth so existing user preferences survive — this
//  module derives effective state and supplies smart defaults for
//  languages the user hasn't pinned.
//

import Foundation
import BurinCore

enum InlineCompletionReplayMode: String, CaseIterable, Identifiable, Sendable {
    case full
    case metadataOnly = "metadata_only"
    case off

    var id: String { rawValue }
}

struct InlineCompletionGovernancePolicy: Equatable, Sendable {
    var enabled: Bool = true
    var allowedLanguages: Set<String> = []
    var deniedLanguages: Set<String> = []
    var allowedProviders: Set<String> = []
    var deniedProviders: Set<String> = []
    var allowedModels: Set<String> = []
    var deniedModels: Set<String> = []
    var remoteModelsAllowed: Bool = true
    var codebaseContextAllowed: Bool = true
    var maxLatencyMs: Int = InlineCompletionPolicy.defaultLatencyBudgetMs
    var maxCostPer1kUSD: Double = InlineCompletionPolicy.defaultCostCapPer1kUSD
    var maxPromptChars: Int = 32_000
    var replayMode: InlineCompletionReplayMode = InlineCompletionPolicy.defaultReplayMode
    var emitTrustEvents: Bool = InlineCompletionPolicy.defaultTrustEmit
    var minConfidence: Double?
    var retentionDays: Int = 30
}

struct InlineCompletionGovernanceDecision: Equatable, Sendable {
    let allowed: Bool
    let reasonCode: String
    let userMessage: String

    static let allowed = InlineCompletionGovernanceDecision(
        allowed: true,
        reasonCode: "allowed",
        userMessage: ""
    )
}

enum InlineCompletionPolicy {
    static let latencyBudgetDefaultsKey = "burin_completionLatencyBudgetMs"
    static let costCapDefaultsKey = "burin_completionCostCapPer1kUSD"
    static let replayModeDefaultsKey = "burin_completionReplayMode"
    static let trustEmitDefaultsKey = "burin_completionTrustEmit"
    static let perLanguageOverrideDefaultsKey = "burin_completionLanguageOverrides"

    static let policyFileName = "completions.policy.json"

    static let minLatencyBudgetMs: Int = 50
    static let maxLatencyBudgetMs: Int = 500
    static let defaultLatencyBudgetMs: Int = 200

    static let defaultCostCapPer1kUSD: Double = 0
    static let defaultReplayMode: InlineCompletionReplayMode = .full
    static let defaultTrustEmit: Bool = true

    /// Languages we actively gate off by default. Prose completions create
    /// more noise than value, so markdown is off until the user explicitly
    /// opts in. Every other language is enabled unless either the legacy
    /// CSV disabled list or a per-language override turns it off.
    static let defaultOffLanguages: Set<String> = ["markdown", "md"]

    static func latencyBudgetMs(defaults: UserDefaults = .standard) -> Int {
        let raw = defaults.integer(forKey: latencyBudgetDefaultsKey)
        guard raw > 0 else { return defaultLatencyBudgetMs }
        return min(maxLatencyBudgetMs, max(minLatencyBudgetMs, raw))
    }

    static func setLatencyBudgetMs(_ value: Int, defaults: UserDefaults = .standard) {
        let clamped = min(maxLatencyBudgetMs, max(minLatencyBudgetMs, value))
        defaults.set(clamped, forKey: latencyBudgetDefaultsKey)
    }

    static func costCapPer1kUSD(defaults: UserDefaults = .standard) -> Double {
        let raw = defaults.double(forKey: costCapDefaultsKey)
        return raw > 0 ? raw : defaultCostCapPer1kUSD
    }

    static func setCostCapPer1kUSD(_ value: Double, defaults: UserDefaults = .standard) {
        defaults.set(max(0, value), forKey: costCapDefaultsKey)
    }

    /// Block when the measured cost exceeds the per-1k cap or an earlier
    /// request's cost is unavailable. Zero disables the gate. The first
    /// request is admitted so the session can establish a measurement.
    @MainActor
    static func isCostCapBlocking(
        defaults: UserDefaults = .standard,
        telemetry: GhostTextTelemetry? = nil
    ) -> Bool {
        let cap = costCapPer1kUSD(defaults: defaults)
        return isCostCapBlocking(cap: cap, telemetry: telemetry)
    }

    @MainActor
    static func isCostCapBlocking(
        cap: Double,
        telemetry: GhostTextTelemetry? = nil
    ) -> Bool {
        guard cap > 0 else { return false }
        let snapshot = (telemetry ?? .shared).snapshot
        guard snapshot.modelRequestCount > 0 else { return false }
        guard let cost = snapshot.completeCostUSD else { return true }
        guard let perThousand = snapshot.costPerThousandCompletionsUSD else { return cost > 0 }
        return perThousand >= cap
    }

    static func replayMode(defaults: UserDefaults = .standard) -> InlineCompletionReplayMode {
        if let raw = defaults.string(forKey: replayModeDefaultsKey),
           let mode = InlineCompletionReplayMode(rawValue: raw) {
            return mode
        }
        return defaultReplayMode
    }

    static func setReplayMode(_ mode: InlineCompletionReplayMode, defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: replayModeDefaultsKey)
    }

    static func trustEmitEnabled(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: trustEmitDefaultsKey) == nil {
            return defaultTrustEmit
        }
        return defaults.bool(forKey: trustEmitDefaultsKey)
    }

    static func setTrustEmitEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: trustEmitDefaultsKey)
    }

    static func effectiveGovernance(
        projectRoot: String?,
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        burinDirectory: String = BurinPlatformPaths.burinDirectory
    ) -> InlineCompletionGovernancePolicy {
        var policy = InlineCompletionGovernancePolicy(
            maxLatencyMs: latencyBudgetMs(defaults: defaults),
            maxCostPer1kUSD: costCapPer1kUSD(defaults: defaults),
            replayMode: replayMode(defaults: defaults),
            emitTrustEvents: trustEmitEnabled(defaults: defaults)
        )
        policy.deniedLanguages.formUnion(defaultOffLanguages)
        policy.deniedLanguages.formUnion(CompletionModelSettings.disabledLanguages(defaults: defaults))

        // The global policy lives in the Burin home, so BURIN_HOME isolates it
        // like every other shared setting.
        let globalPolicyURL = URL(fileURLWithPath: burinDirectory, isDirectory: true)
            .appendingPathComponent(policyFileName, isDirectory: false)
        policy.merge(filePolicy(at: globalPolicyURL))

        if let projectRoot, !projectRoot.isEmpty {
            let projectPolicyURL = URL(fileURLWithPath: projectRoot)
                .appendingPathComponent(".burin", isDirectory: true)
                .appendingPathComponent(policyFileName, isDirectory: false)
            policy.merge(filePolicy(at: projectPolicyURL))
        }

        policy.merge(environmentPolicy(environment))
        policy.maxLatencyMs = min(maxLatencyBudgetMs, max(minLatencyBudgetMs, policy.maxLatencyMs))
        policy.maxCostPer1kUSD = max(0, policy.maxCostPer1kUSD)
        policy.maxPromptChars = max(1, policy.maxPromptChars)
        policy.retentionDays = max(1, policy.retentionDays)
        return policy
    }

    static func decision(
        policy: InlineCompletionGovernancePolicy,
        language: String,
        route: CompletionModelRoute,
        promptChars: Int,
        hasCodebaseContext: Bool
    ) -> InlineCompletionGovernanceDecision {
        let normalizedLanguage = CompletionModelSettings.normalizeLanguage(language)
        let provider = route.providerName.lowercased()
        let model = route.modelID.lowercased()

        guard policy.enabled else {
            return denied("disabled", "Suggestions are turned off for this workspace.")
        }
        if policy.deniedLanguages.contains(normalizedLanguage) ||
            (!policy.allowedLanguages.isEmpty && !policy.allowedLanguages.contains(normalizedLanguage)) {
            return denied("language_blocked", "Suggestions are off for this file type.")
        }
        if policy.deniedProviders.contains(provider) ||
            (!policy.allowedProviders.isEmpty && !policy.allowedProviders.contains(provider)) {
            return denied("provider_blocked", "This suggestion provider is not allowed here.")
        }
        if policy.deniedModels.contains(model) ||
            (!policy.allowedModels.isEmpty && !policy.allowedModels.contains(model)) {
            return denied("model_blocked", "This suggestion model is not allowed here.")
        }
        if !policy.remoteModelsAllowed && !isLocalProvider(route.provider) {
            return denied("remote_models_blocked", "Cloud suggestions are off for this workspace.")
        }
        if hasCodebaseContext && !policy.codebaseContextAllowed {
            return denied("codebase_context_blocked", "Project context is off for this workspace.")
        }
        if promptChars > policy.maxPromptChars {
            return denied("prompt_too_large", "The suggestion context is too large.")
        }
        return .allowed
    }

    /// Resolve the effective "is this language enabled?" verdict by
    /// composing: (1) explicit per-language override the user set in
    /// Settings, (2) the legacy disabled-languages CSV from
    /// `CompletionModelSettings`, (3) our default-on/default-off lists.
    static func isLanguageEnabled(_ language: String, defaults: UserDefaults = .standard) -> Bool {
        let normalized = CompletionModelSettings.normalizeLanguage(language)
        guard !normalized.isEmpty else { return true }
        if let override = languageOverride(for: normalized, defaults: defaults) {
            return override
        }
        if !CompletionModelSettings.isEnabled(for: normalized, defaults: defaults) {
            return false
        }
        if defaultOffLanguages.contains(normalized) {
            return false
        }
        return true
    }

    static func setLanguageOverride(
        _ language: String,
        enabled: Bool?,
        defaults: UserDefaults = .standard
    ) {
        let normalized = CompletionModelSettings.normalizeLanguage(language)
        guard !normalized.isEmpty else { return }
        var overrides = languageOverrides(defaults: defaults)
        if let enabled {
            overrides[normalized] = enabled
        } else {
            overrides.removeValue(forKey: normalized)
        }
        defaults.set(overrides, forKey: perLanguageOverrideDefaultsKey)
    }

    static func languageOverrides(defaults: UserDefaults = .standard) -> [String: Bool] {
        (defaults.dictionary(forKey: perLanguageOverrideDefaultsKey) as? [String: Bool]) ?? [:]
    }

    private static func languageOverride(for language: String, defaults: UserDefaults) -> Bool? {
        languageOverrides(defaults: defaults)[language]
    }

    /// True when the active route is fully on-device (no network calls
    /// leave the machine for a completion). Drives the privacy badge
    /// in Settings and the `local: true` flag on the replay tape.
    static func isLocalProvider(_ provider: LLMProviderType) -> Bool {
        switch provider {
        case .ollama, .llamacpp, .local, .mlx:
            return true
        case .anthropic, .openai, .huggingface, .openrouter, .vercelAIGateway, .together, .dashscope, .fireworks,
             .moonshot, .deepinfra, .sambanova, .baseten, .bedrock, .cerebras, .cohere, .deepseek, .gemini, .groq,
             .inception, .minimax, .mistral, .nvidia, .vertex, .xai, .zai:
            return false
        }
    }

    private static func denied(_ code: String, _ message: String) -> InlineCompletionGovernanceDecision {
        InlineCompletionGovernanceDecision(allowed: false, reasonCode: code, userMessage: message)
    }

    private static func filePolicy(at url: URL) -> InlineCompletionGovernancePatch {
        guard let data = try? Data(contentsOf: url) else { return InlineCompletionGovernancePatch() }
        return (try? JSONDecoder().decode(InlineCompletionGovernancePatch.self, from: data))
            ?? InlineCompletionGovernancePatch()
    }

    private static func environmentPolicy(_ environment: [String: String]) -> InlineCompletionGovernancePatch {
        var patch = InlineCompletionGovernancePatch()
        patch.enabled = boolEnv(environment["BURIN_COMPLETION_ENABLED"])
        patch.allowedLanguages = languageListEnv(environment["BURIN_COMPLETION_ALLOWED_LANGUAGES"])
        patch.deniedLanguages = languageListEnv(
            environment["BURIN_COMPLETION_DENIED_LANGUAGES"]
                ?? environment["BURIN_COMPLETION_DISABLED_LANGUAGES"]
        )
        patch.allowedProviders = listEnv(environment["BURIN_COMPLETION_ALLOWED_PROVIDERS"])
        patch.deniedProviders = listEnv(environment["BURIN_COMPLETION_DENIED_PROVIDERS"])
        patch.allowedModels = listEnv(environment["BURIN_COMPLETION_ALLOWED_MODELS"])
        patch.deniedModels = listEnv(environment["BURIN_COMPLETION_DENIED_MODELS"])
        patch.remoteModelsAllowed = boolEnv(environment["BURIN_COMPLETION_ALLOW_REMOTE_MODELS"])
        patch.codebaseContextAllowed = boolEnv(environment["BURIN_COMPLETION_ALLOW_CODEBASE_CONTEXT"])
        patch.maxPromptChars = intEnv(environment["BURIN_COMPLETION_MAX_PROMPT_CHARS"])
        patch.maxLatencyMs = intEnv(environment["BURIN_COMPLETION_MAX_LATENCY_MS"])
        patch.maxCostPer1kUSD = doubleEnv(environment["BURIN_COMPLETION_MAX_COST_PER_1K_USD"])
        patch.promptRecording = environment["BURIN_COMPLETION_PROMPT_RECORDING"]
        patch.emitTrustEvents = boolEnv(environment["BURIN_COMPLETION_EMIT_TRUST_EVENTS"])
        patch.retentionDays = intEnv(environment["BURIN_COMPLETION_RETENTION_DAYS"])
        return patch
    }

    private static func listEnv(_ raw: String?) -> [String]? {
        guard let raw else { return nil }
        return raw
            .components(separatedBy: CharacterSet(charactersIn: ", \n\t"))
            .map(normalizePolicyValue)
            .filter { !$0.isEmpty }
    }

    private static func languageListEnv(_ raw: String?) -> [String]? {
        guard let raw else { return nil }
        return raw
            .components(separatedBy: CharacterSet(charactersIn: ", \n\t"))
            .map(CompletionModelSettings.normalizeLanguage)
            .filter { !$0.isEmpty }
    }

    private static func normalizePolicyValue(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func boolEnv(_ raw: String?) -> Bool? {
        guard let raw else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on":
            return true
        case "0", "false", "no", "off":
            return false
        default:
            return nil
        }
    }

    private static func intEnv(_ raw: String?) -> Int? {
        raw.flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    private static func doubleEnv(_ raw: String?) -> Double? {
        raw.flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
}

private struct InlineCompletionGovernancePatch: Decodable {
    var enabled: Bool?
    var allowedLanguages: [String]?
    var deniedLanguages: [String]?
    var disabledLanguages: [String]?
    var allowedProviders: [String]?
    var deniedProviders: [String]?
    var allowedModels: [String]?
    var deniedModels: [String]?
    var remoteModelsAllowed: Bool?
    var allowRemoteModels: Bool?
    var codebaseContextAllowed: Bool?
    var allowCodebaseContext: Bool?
    var maxLatencyMs: Int?
    var latencyBudgetMs: Int?
    var maxCostPer1kUSD: Double?
    var maxPromptChars: Int?
    var promptRecording: String?
    var replayMode: String?
    var emitTrustEvents: Bool?
    var minConfidence: Double?
    var retentionDays: Int?
    var languages: AllowDenyList?
    var providers: AllowDenyList?
    var models: AllowDenyList?

    struct AllowDenyList: Decodable {
        var allow: [String]?
        var deny: [String]?
    }
}

private extension InlineCompletionGovernancePolicy {
    mutating func merge(_ patch: InlineCompletionGovernancePatch) {
        if let enabled = patch.enabled { self.enabled = enabled }
        mergeLanguageSet(&allowedLanguages, patch.allowedLanguages ?? patch.languages?.allow)
        mergeLanguageSet(&deniedLanguages, patch.deniedLanguages ?? patch.disabledLanguages ?? patch.languages?.deny)
        mergePolicySet(&allowedProviders, patch.allowedProviders ?? patch.providers?.allow)
        mergePolicySet(&deniedProviders, patch.deniedProviders ?? patch.providers?.deny)
        mergePolicySet(&allowedModels, patch.allowedModels ?? patch.models?.allow)
        mergePolicySet(&deniedModels, patch.deniedModels ?? patch.models?.deny)
        if let remote = patch.remoteModelsAllowed ?? patch.allowRemoteModels {
            remoteModelsAllowed = remote
        }
        if let codebase = patch.codebaseContextAllowed ?? patch.allowCodebaseContext {
            codebaseContextAllowed = codebase
        }
        if let latency = patch.maxLatencyMs ?? patch.latencyBudgetMs {
            maxLatencyMs = latency
        }
        if let cost = patch.maxCostPer1kUSD { maxCostPer1kUSD = cost }
        if let maxPromptChars = patch.maxPromptChars { self.maxPromptChars = maxPromptChars }
        if let recording = patch.promptRecording ?? patch.replayMode,
           let mode = InlineCompletionReplayMode(governanceValue: recording) {
            replayMode = mode
        }
        if let emitTrustEvents = patch.emitTrustEvents { self.emitTrustEvents = emitTrustEvents }
        if let minConfidence = patch.minConfidence { self.minConfidence = minConfidence }
        if let retentionDays = patch.retentionDays { self.retentionDays = retentionDays }
    }

    private func mergeLanguageSet(_ destination: inout Set<String>, _ values: [String]?) {
        guard let values else { return }
        destination = Set(values.map(CompletionModelSettings.normalizeLanguage).filter { !$0.isEmpty })
    }

    private func mergePolicySet(_ destination: inout Set<String>, _ values: [String]?) {
        guard let values else { return }
        destination = Set(
            values
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
    }
}

private extension InlineCompletionReplayMode {
    init?(governanceValue: String) {
        switch governanceValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "full":
            self = .full
        case "metadata", "metadata_only", "metadata-only":
            self = .metadataOnly
        case "off", "none", "disabled":
            self = .off
        default:
            return nil
        }
    }
}
