//
//  AgentPipelineConfig.swift
//  BurinCore
//
//  Configuration for the agent pipeline. Value type that captures all settings
//  needed to run a Harn pipeline. Passed to AgentContext which owns it.
//

import Foundation

public struct AgentPipelineConfig {

    /// Planning model selection for the Harn VM.
    public let selectedModelId: String
    public let selectedProvider: String

    /// Optional executor model selection. When nil, the planner model is reused.
    public let executorModelId: String?
    public let executorProvider: String?

    /// Optional EXPLICIT smart-escalation target override. Normally nil: when
    /// the verification-escalation ladder is armed, the Harn pipeline derives
    /// the target itself from the provider catalog
    /// (`lib/runtime/smart-escalation.harn`). Set these only to pin an exact
    /// operator-chosen target; they pass through to `smart_model` /
    /// `smart_provider` in the pipeline input verbatim.
    public let smartModelId: String?
    public let smartProvider: String?
    /// Optional tool-call format to thread for the explicit smart-escalation
    /// target; when nil the runner falls back to the catalog's preferred
    /// format for `smartModelId`.
    public let smartToolFormat: String?

    /// Maximum time for the entire pipeline run
    public var maxDurationSeconds: TimeInterval

    /// Dry-run mode: dump context and exit without calling LLM
    public var dryRun: Bool

    /// Whether the auto pipeline should persist a post-run reflection and lessons.
    public var enableReflection: Bool

    /// Stop after the first-order plan is produced.
    public var planOnly: Bool

    /// Optional approval handler: pauses after planning for user approval.
    /// Returns true to proceed, false to abort. When nil, auto-approves.
    public var approvalHandler: (@Sendable (PlanResult) async -> Bool)?

    /// Optional workflow-owned verification command.
    public var verifyCommand: String?

    /// Optional Harn agent transcript session id to resume.
    public var resumeSessionId: String?

    /// Optional Harn agent-loop snapshot path to restore.
    public var resumeStatePath: String?

    /// Optional Harn agent-loop snapshot path to write when the run exits.
    public var persistStatePath: String?

    /// User-facing approval mode projected into Harn's declarative
    /// `approval_policy` on each turn.
    public var approvalMode: PermissionApprovalMode

    /// Who answers a call `approvalMode` sends to `ask`, projected as
    /// `approval_resolver`.
    public var approvalResolver: PermissionApprovalResolver

    /// User-facing prompt-injection defense posture projected into Harn's
    /// `security_policy(...)`. `nil` leaves the runtime default (spotlight)
    /// in effect without pushing an override.
    public var securityMode: SecurityDetectionMode?

    /// Optional Harn guard catalog id to use when `securityMode == .localMl`.
    /// Harn owns catalog resolution and falls back to its default when this is
    /// unset.
    public var securityGuardModel: String?

    /// Bundled Harn pipeline to run.
    public var pipelineName: String

    /// Explicit path to the Rust harn binary. When nil, searches bundled, PATH, ~/.cargo/bin.
    public var harnBinaryPath: String?

    /// Context window size in tokens for the selected model.
    /// Used by Harn VM to configure auto-compaction thresholds.
    /// When nil, Harn auto-detects from the provider.
    public var contextWindow: Int?

    /// Extra environment variables for the Harn VM process (API keys from .env).
    public var extraEnvironment: [String: String]

    /// User-facing conversation language. The pipeline projects this
    /// into a "Respond in X" system-prompt directive so the agent
    /// replies in the user's language even when system prompts and
    /// tool descriptions are authored in English. `.system` defers to
    /// the host locale at runtime.
    public var conversationLanguage: ConversationLanguage

    public init(
        selectedModelId: String,
        selectedProvider: String,
        executorModelId: String? = nil,
        executorProvider: String? = nil,
        smartModelId: String? = nil,
        smartProvider: String? = nil,
        smartToolFormat: String? = nil,
        maxDurationSeconds: TimeInterval = 300,
        dryRun: Bool = false,
        enableReflection: Bool = false,
        planOnly: Bool = false,
        approvalHandler: (@Sendable (PlanResult) async -> Bool)? = nil,
        verifyCommand: String? = nil,
        resumeSessionId: String? = nil,
        resumeStatePath: String? = nil,
        persistStatePath: String? = nil,
        approvalMode: PermissionApprovalMode = .auto,
        approvalResolver: PermissionApprovalResolver = .host,
        securityMode: SecurityDetectionMode? = nil,
        securityGuardModel: String? = nil,
        pipelineName: String = "mode/auto",
        harnBinaryPath: String? = nil,
        contextWindow: Int? = nil,
        extraEnvironment: [String: String] = [:],
        conversationLanguage: ConversationLanguage = .system
    ) {
        self.selectedModelId = selectedModelId
        self.selectedProvider = selectedProvider
        self.executorModelId = executorModelId
        self.executorProvider = executorProvider
        self.smartModelId = smartModelId
        self.smartProvider = smartProvider
        self.smartToolFormat = smartToolFormat
        self.maxDurationSeconds = maxDurationSeconds
        self.dryRun = dryRun
        self.enableReflection = enableReflection
        self.planOnly = planOnly
        self.approvalHandler = approvalHandler
        self.verifyCommand = verifyCommand
        self.resumeSessionId = resumeSessionId
        self.resumeStatePath = resumeStatePath
        self.persistStatePath = persistStatePath
        self.approvalMode = approvalMode
        self.approvalResolver = approvalResolver
        self.securityMode = securityMode
        self.securityGuardModel = securityGuardModel
        self.pipelineName = pipelineName
        self.harnBinaryPath = harnBinaryPath
        self.contextWindow = contextWindow
        self.extraEnvironment = extraEnvironment
        self.conversationLanguage = conversationLanguage
    }
}

extension AgentPipelineConfig {
    /// Server-driven feature flag that can roll a stronger *default* prompt-injection
    /// posture out gradually (percent_rollout) without a code change. Consulted only
    /// when the user/operator has not explicitly chosen a mode.
    public static let defaultSecurityPostureFlag = "security.default_posture"

    /// Resolve the prompt-injection posture to dispatch. An explicit user or operator
    /// selection always wins; otherwise a `security.default_posture` flag variant can
    /// supply a stronger default (`spotlight` / `strict` / `local-ml`). Any other value —
    /// including the `off` fallback, an absent flag, or an unknown variant — resolves to
    /// `nil`, leaving Harn's built-in `spotlight` default untouched (byte-identical).
    ///
    /// A rollout flag deliberately cannot *disable* the defenses (no mapping to `.off`):
    /// opting out stays an explicit user action via `securityMode`, so a misconfigured
    /// flag can never silently strip protection.
    public func effectiveSecurityMode(
        featureFlags: FeatureFlags = .shared
    ) -> SecurityDetectionMode? {
        if let securityMode { return securityMode }
        switch featureFlags.variant(Self.defaultSecurityPostureFlag, fallback: "off").variant {
        case "spotlight": return .spotlight
        case "strict": return .strict
        case "local-ml": return .localMl
        default: return nil
        }
    }

    public func shouldPreferGuardNeuralRuntime(
        featureFlags: FeatureFlags = .shared
    ) -> Bool {
        guard securityMode == .localMl else { return false }
        return featureFlags.variant("security.guard_neural_runtime", fallback: "off").isOn
    }

    public func effectiveSelectedContextWindow(
        registry: ProviderRegistry = .shared,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int? {
        if let contextWindow {
            return contextWindow
        }

        let resolved = registry.resolve(modelID: selectedModelId)
        let canonicalModelID = resolved?.modelID ?? selectedModelId
        let provider = (resolved?.provider ?? selectedProvider).lowercased()
        let catalogContextWindow = registry.modelEntry(id: canonicalModelID)?.effectiveContextWindow
        let effectiveEnvironment = environment.merging(extraEnvironment) { _, configured in configured }

        if provider == "ollama" {
            return OllamaRuntimeSettings.resolvedNumCtx(environment: effectiveEnvironment)
        }
        if provider == "llamacpp" {
            return OllamaRuntimeSettings.explicitNumCtx(environment: effectiveEnvironment) ?? catalogContextWindow
        }
        return catalogContextWindow
    }
}
