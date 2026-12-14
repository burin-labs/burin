import Foundation

/// Where a persona was discovered from. Harn owns persona metadata; Burin
/// keeps this small source tag only so the manager can group local views.
public enum PersonaSource: String, Codable, Sendable, CaseIterable {
    case package
    case repo
    case workspace

    public var displayName: String {
        switch self {
        case .package: return "Harn"
        case .repo: return "Repository"
        case .workspace: return "Workspace"
        }
    }
}

/// Host-facing risk tier derived from Harn's canonical autonomy tier.
public enum PersonaAutonomy: String, Codable, Sendable, CaseIterable {
    case read
    case suggest
    case edit
    case delete

    public var displayName: String {
        switch self {
        case .read: return "Read-only"
        case .suggest: return "Suggest"
        case .edit: return "Edit"
        case .delete: return "Delete"
        }
    }

    public var privilegeRank: Int {
        switch self {
        case .read: return 0
        case .suggest: return 1
        case .edit: return 2
        case .delete: return 3
        }
    }

    fileprivate var harnTier: HarnPersonaAutonomyTier {
        switch self {
        case .read: return .shadow
        case .suggest: return .suggest
        case .edit: return .actWithApproval
        case .delete: return .actAuto
        }
    }
}

public enum PersonaSideEffect: String, Codable, Sendable, CaseIterable {
    case none
    case repoLocal = "repo_local"
    case network
    case external

    public var displayName: String {
        switch self {
        case .none: return "No side effects"
        case .repoLocal: return "Touches repo"
        case .network: return "Network"
        case .external: return "External system"
        }
    }
}

public enum HarnPersonaAutonomyTier: String, Codable, Sendable, CaseIterable {
    case shadow
    case suggest
    case actWithApproval = "act_with_approval"
    case actAuto = "act_auto"

    public var hostAutonomy: PersonaAutonomy {
        switch self {
        case .shadow: return .read
        case .suggest: return .suggest
        case .actWithApproval: return .edit
        case .actAuto: return .delete
        }
    }
}

public enum HarnPersonaReceiptPolicy: String, Codable, Sendable, CaseIterable {
    case optional
    case required
    case disabled
}

public enum PersonaTriggerKind: String, Codable, Sendable, CaseIterable {
    case manual
    case event
    case schedule
}

public struct PersonaTrigger: Codable, Equatable, Sendable {
    public let kind: PersonaTriggerKind
    public let label: String
    public let value: String?

    public init(kind: PersonaTriggerKind, label: String, value: String? = nil) {
        self.kind = kind
        self.label = label
        self.value = value
    }
}

public struct PersonaBudgets: Codable, Equatable, Sendable {
    public let maxTurns: Int?
    public let maxTokens: Int?
    public let maxUSD: Double?

    public init(maxTurns: Int? = nil, maxTokens: Int? = nil, maxUSD: Double? = nil) {
        self.maxTurns = maxTurns
        self.maxTokens = maxTokens
        self.maxUSD = maxUSD
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case maxTurns, maxTokens, maxUSD }
}

public struct PersonaBudgetPolicy: Codable, Equatable, Sendable {
    public let dailyUSD: Double?
    public let hourlyUSD: Double?
    public let runUSD: Double?
    public let frontierEscalations: Int?
    public let maxTokens: Int?
    public let maxRuntimeSeconds: Int?

    public init(
        dailyUSD: Double? = nil,
        hourlyUSD: Double? = nil,
        runUSD: Double? = nil,
        frontierEscalations: Int? = nil,
        maxTokens: Int? = nil,
        maxRuntimeSeconds: Int? = nil
    ) {
        self.dailyUSD = dailyUSD
        self.hourlyUSD = hourlyUSD
        self.runUSD = runUSD
        self.frontierEscalations = frontierEscalations
        self.maxTokens = maxTokens
        self.maxRuntimeSeconds = maxRuntimeSeconds
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case dailyUSD, hourlyUSD, runUSD, frontierEscalations, maxTokens, maxRuntimeSeconds
    }

    public var hostBudgets: PersonaBudgets {
        PersonaBudgets(maxTokens: maxTokens, maxUSD: runUSD ?? dailyUSD)
    }
}

public struct PersonaModelPolicy: Codable, Equatable, Sendable {
    public let defaultModel: String?
    public let escalationModel: String?
    public let fallbackModels: [String]
    public let reasoningEffort: String?
    public let allowOverride: Bool

    public init(
        defaultModel: String? = nil,
        escalationModel: String? = nil,
        fallbackModels: [String] = [],
        reasoningEffort: String? = nil,
        allowOverride: Bool = true
    ) {
        self.defaultModel = defaultModel
        self.escalationModel = escalationModel
        self.fallbackModels = fallbackModels
        self.reasoningEffort = reasoningEffort
        self.allowOverride = allowOverride
    }

    public init(preferred: String, fallback: String? = nil, allowOverride: Bool = true) {
        self.defaultModel = preferred
        self.escalationModel = fallback
        self.fallbackModels = fallback.map { [$0] } ?? []
        self.reasoningEffort = nil
        self.allowOverride = allowOverride
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case defaultModel, escalationModel, fallbackModels, reasoningEffort, allowOverride
    }

    public var preferred: String { defaultModel ?? "selected" }
    public var fallback: String? { escalationModel ?? fallbackModels.first }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.defaultModel = try c.decodeIfPresent(String.self, forKey: .defaultModel)
        self.escalationModel = try c.decodeIfPresent(String.self, forKey: .escalationModel)
        self.fallbackModels = try c.decodeIfPresent([String].self, forKey: .fallbackModels) ?? []
        self.reasoningEffort = try c.decodeIfPresent(String.self, forKey: .reasoningEffort)
        self.allowOverride = try c.decodeIfPresent(Bool.self, forKey: .allowOverride) ?? true
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(defaultModel, forKey: .defaultModel)
        try c.encodeIfPresent(escalationModel, forKey: .escalationModel)
        try c.encode(fallbackModels, forKey: .fallbackModels)
        try c.encodeIfPresent(reasoningEffort, forKey: .reasoningEffort)
        try c.encode(allowOverride, forKey: .allowOverride)
    }
}

public struct PersonaHandoff: Codable, Equatable, Sendable {
    public let name: String
    public let description: String
    public let schemaRef: String?

    public init(name: String, description: String, schemaRef: String? = nil) {
        self.name = name
        self.description = description
        self.schemaRef = schemaRef
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case name, description, schemaRef }
}

public struct PersonaContextPack: Codable, Equatable, Sendable {
    public let name: String
    public let description: String

    public init(name: String, description: String) {
        self.name = name
        self.description = description
    }
}

public struct PersonaEvalReference: Codable, Equatable, Sendable {
    public let name: String
    public let path: String

    public init(name: String, path: String) {
        self.name = name
        self.path = path
    }
}

public struct PersonaReceiptPolicy: Codable, Equatable, Sendable {
    public let required: Bool
    public let redactPaths: [String]

    public init(required: Bool, redactPaths: [String] = []) {
        self.required = required
        self.redactPaths = redactPaths
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case required, redactPaths }
}

public struct PersonaFixture: Codable, Equatable, Sendable {
    public let name: String
    public let description: String
    public let payload: HarnValue
    public let estimatedCostCents: Int?

    public init(
        name: String,
        description: String,
        payload: HarnValue,
        estimatedCostCents: Int? = nil
    ) {
        self.name = name
        self.description = description
        self.payload = payload
        self.estimatedCostCents = estimatedCostCents
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case name, description, payload, estimatedCostCents
    }
}

public struct PersonaHarnPackage: Codable, Equatable, Sendable {
    public let manifest: String
    public let persona: String
    public let package: String?

    public init(manifest: String, persona: String, package: String? = nil) {
        self.manifest = manifest
        self.persona = persona
        self.package = package
    }
}

public struct PersonaPackageSource: Codable, Equatable, Sendable {
    public let package: String?
    public let path: String?
    public let git: String?
    public let rev: String?

    public init(package: String? = nil, path: String? = nil, git: String? = nil, rev: String? = nil) {
        self.package = package
        self.path = path
        self.git = git
        self.rev = rev
    }
}

public struct PersonaRolloutPolicy: Codable, Equatable, Sendable {
    public let mode: String?
    public let percentage: Int?
    public let cohorts: [String]

    public init(mode: String? = nil, percentage: Int? = nil, cohorts: [String] = []) {
        self.mode = mode
        self.percentage = percentage
        self.cohorts = cohorts
    }
}

public struct PersonaStepRetry: Codable, Equatable, Sendable {
    public let maxAttempts: Int

    private enum CodingKeys: String, SnakeCaseCodingKey { case maxAttempts }
}

public struct PersonaStepBudget: Codable, Equatable, Sendable {
    public let maxTokens: Int?
    public let maxUSD: Double?

    private enum CodingKeys: String, SnakeCaseCodingKey { case maxTokens, maxUSD }
}

public struct PersonaStepMetadata: Codable, Equatable, Sendable {
    public let name: String
    public let function: String
    public let model: String?
    public let approval: String?
    public let receipt: String?
    public let errorBoundary: String?
    public let retry: PersonaStepRetry?
    public let budget: PersonaStepBudget?
    public let line: Int?

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case name, function, model, approval, receipt, errorBoundary, retry, budget, line
    }
}

public struct PersonaManifestLocation: Codable, Equatable, Sendable {
    public let manifestPath: String
    public let manifestDir: String

    private enum CodingKeys: String, SnakeCaseCodingKey { case manifestPath, manifestDir }
}

public struct PersonaManifest: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let version: String
    public let description: String
    public let entryWorkflow: String
    public let tools: [String]
    public let capabilities: [String]
    public let autonomyTier: HarnPersonaAutonomyTier
    public let receiptPolicy: HarnPersonaReceiptPolicy
    public let triggerNames: [String]
    public let scheduleNames: [String]
    public let modelPolicy: PersonaModelPolicy
    public let budget: PersonaBudgetPolicy
    public let handoffTargets: [String]
    public let contextPackNames: [String]
    public let evalNames: [String]
    public let steps: [PersonaStepMetadata]
    public let owner: String?
    public let packageSource: PersonaPackageSource
    public let rolloutPolicy: PersonaRolloutPolicy
    public let manifestLocation: PersonaManifestLocation?
    public var source: PersonaSource
    public let installedFrom: String?
    public let displayNameOverride: String?
    public let fixtureOverrides: [PersonaFixture]?
    public let hostMaxTurns: Int?
    public let receiptRedactPaths: [String]

    public init(
        id: String,
        name: String,
        description: String,
        version: String,
        iconName: String,
        pipeline: String,
        autonomy: PersonaAutonomy,
        sideEffect: PersonaSideEffect,
        riskyCapabilities: [String],
        triggers: [PersonaTrigger],
        tools: [String],
        budgets: PersonaBudgets,
        modelPolicy: PersonaModelPolicy,
        handoffs: [PersonaHandoff],
        contextPacks: [PersonaContextPack],
        evals: [PersonaEvalReference],
        receipts: PersonaReceiptPolicy,
        fixtures: [PersonaFixture],
        harnPackage: PersonaHarnPackage? = nil,
        source: PersonaSource = .package,
        installedFrom: String? = nil
    ) {
        self.id = id
        self.version = version
        self.description = description
        self.entryWorkflow = harnPackage == nil ? pipeline : "manifest.harn#run"
        self.tools = tools
        self.capabilities = riskyCapabilities
        self.autonomyTier = autonomy.harnTier
        self.receiptPolicy = receipts.required ? .required : .optional
        self.triggerNames = triggers.compactMap { trigger in
            trigger.kind == .event ? trigger.value : nil
        }
        self.scheduleNames = triggers.compactMap { trigger in
            trigger.kind == .schedule ? trigger.value : nil
        }
        self.modelPolicy = modelPolicy
        self.budget = PersonaBudgetPolicy(
            runUSD: budgets.maxUSD,
            maxTokens: budgets.maxTokens
        )
        self.handoffTargets = handoffs.map(\.name)
        self.contextPackNames = contextPacks.map(\.name)
        self.evalNames = evals.map(\.name)
        self.steps = []
        self.owner = nil
        self.packageSource = PersonaPackageSource(
            package: harnPackage?.package,
            path: harnPackage?.manifest
                .split(separator: "/")
                .dropLast()
                .joined(separator: "/")
        )
        self.rolloutPolicy = PersonaRolloutPolicy()
        self.manifestLocation = harnPackage.map {
            let manifest = $0.manifest
            return PersonaManifestLocation(
                manifestPath: manifest,
                manifestDir: URL(fileURLWithPath: manifest).deletingLastPathComponent().path
            )
        }
        self.source = source
        self.installedFrom = installedFrom
        self.displayNameOverride = name
        self.fixtureOverrides = fixtures.isEmpty ? nil : fixtures
        self.hostMaxTurns = budgets.maxTurns
        self.receiptRedactPaths = receipts.redactPaths
    }

    private enum CodingKeys: String, CodingKey {
        case id = "name"
        case version
        case description
        case entryWorkflow = "entry_workflow"
        case tools
        case capabilities
        case autonomyTier = "autonomy_tier"
        case receiptPolicy = "receipt_policy"
        case triggerNames = "triggers"
        case scheduleNames = "schedules"
        case modelPolicy = "model_policy"
        case budget
        case handoffTargets = "handoffs"
        case contextPackNames = "context_packs"
        case evalNames = "evals"
        case steps
        case owner
        case packageSource = "package_source"
        case rolloutPolicy = "rollout_policy"
        case manifestLocation = "source"
        case source = "catalog_source"
        case installedFrom = "installed_from"
        case displayNameOverride = "display_name"
        case fixtureOverrides = "fixtures"
        case hostMaxTurns = "host_max_turns"
        case receiptRedactPaths = "receipt_redact_paths"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.version = try c.decodeIfPresent(String.self, forKey: .version) ?? "0.1.0"
        self.description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        self.entryWorkflow = try c.decodeIfPresent(String.self, forKey: .entryWorkflow) ?? ""
        self.tools = try c.decodeIfPresent([String].self, forKey: .tools) ?? []
        self.capabilities = try c.decodeIfPresent([String].self, forKey: .capabilities) ?? []
        self.autonomyTier = try c.decodeIfPresent(HarnPersonaAutonomyTier.self, forKey: .autonomyTier) ?? .shadow
        self.receiptPolicy = try c.decodeIfPresent(HarnPersonaReceiptPolicy.self, forKey: .receiptPolicy) ?? .optional
        self.triggerNames = try c.decodeIfPresent([String].self, forKey: .triggerNames) ?? []
        self.scheduleNames = try c.decodeIfPresent([String].self, forKey: .scheduleNames) ?? []
        self.modelPolicy = try c.decodeIfPresent(PersonaModelPolicy.self, forKey: .modelPolicy)
            ?? PersonaModelPolicy(defaultModel: "selected")
        self.budget = try c.decodeIfPresent(PersonaBudgetPolicy.self, forKey: .budget) ?? PersonaBudgetPolicy()
        self.handoffTargets = try c.decodeIfPresent([String].self, forKey: .handoffTargets) ?? []
        self.contextPackNames = try c.decodeIfPresent([String].self, forKey: .contextPackNames) ?? []
        self.evalNames = try c.decodeIfPresent([String].self, forKey: .evalNames) ?? []
        self.steps = try c.decodeIfPresent([PersonaStepMetadata].self, forKey: .steps) ?? []
        self.owner = try c.decodeIfPresent(String.self, forKey: .owner)
        self.packageSource = try c.decodeIfPresent(PersonaPackageSource.self, forKey: .packageSource)
            ?? PersonaPackageSource()
        self.rolloutPolicy = try c.decodeIfPresent(PersonaRolloutPolicy.self, forKey: .rolloutPolicy)
            ?? PersonaRolloutPolicy()
        self.manifestLocation = try c.decodeIfPresent(PersonaManifestLocation.self, forKey: .manifestLocation)
        self.source = try c.decodeIfPresent(PersonaSource.self, forKey: .source) ?? .package
        self.installedFrom = try c.decodeIfPresent(String.self, forKey: .installedFrom)
        self.displayNameOverride = try c.decodeIfPresent(String.self, forKey: .displayNameOverride)
        self.fixtureOverrides = try c.decodeIfPresent([PersonaFixture].self, forKey: .fixtureOverrides)
        self.hostMaxTurns = try c.decodeIfPresent(Int.self, forKey: .hostMaxTurns)
        self.receiptRedactPaths = try c.decodeIfPresent([String].self, forKey: .receiptRedactPaths) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(version, forKey: .version)
        try c.encode(description, forKey: .description)
        try c.encode(entryWorkflow, forKey: .entryWorkflow)
        try c.encode(tools, forKey: .tools)
        try c.encode(capabilities, forKey: .capabilities)
        try c.encode(autonomyTier, forKey: .autonomyTier)
        try c.encode(receiptPolicy, forKey: .receiptPolicy)
        try c.encode(triggerNames, forKey: .triggerNames)
        try c.encode(scheduleNames, forKey: .scheduleNames)
        try c.encode(modelPolicy, forKey: .modelPolicy)
        try c.encode(budget, forKey: .budget)
        try c.encode(handoffTargets, forKey: .handoffTargets)
        try c.encode(contextPackNames, forKey: .contextPackNames)
        try c.encode(evalNames, forKey: .evalNames)
        try c.encode(steps, forKey: .steps)
        try c.encodeIfPresent(owner, forKey: .owner)
        try c.encode(packageSource, forKey: .packageSource)
        try c.encode(rolloutPolicy, forKey: .rolloutPolicy)
        try c.encodeIfPresent(manifestLocation, forKey: .manifestLocation)
        try c.encode(source, forKey: .source)
        try c.encodeIfPresent(installedFrom, forKey: .installedFrom)
        try c.encodeIfPresent(displayNameOverride, forKey: .displayNameOverride)
        try c.encodeIfPresent(fixtureOverrides, forKey: .fixtureOverrides)
        try c.encodeIfPresent(hostMaxTurns, forKey: .hostMaxTurns)
        try c.encode(receiptRedactPaths, forKey: .receiptRedactPaths)
    }

    public var name: String { displayName }

    public var displayName: String {
        displayNameOverride?.trimmedNonEmpty ?? id.titleCasedIdentifier
    }

    public var iconName: String {
        switch id {
        case "merge_captain": return "arrow.triangle.merge"
        case "review_captain": return "checkmark.seal"
        case "oncall_captain": return "bell.badge"
        default: return "person.crop.square.badge.gearshape"
        }
    }

    public var pipeline: String { "harn-persona://\(id)" }
    public var autonomy: PersonaAutonomy { autonomyTier.hostAutonomy }
    public var budgets: PersonaBudgets {
        let base = budget.hostBudgets
        return PersonaBudgets(
            maxTurns: hostMaxTurns,
            maxTokens: base.maxTokens,
            maxUSD: base.maxUSD
        )
    }

    public var sideEffect: PersonaSideEffect {
        if tools.contains(where: { ["github", "pagerduty", "slack", "mcp"].contains($0) }) {
            return .external
        }
        if capabilities.contains(where: { $0.hasPrefix("git.") || $0.hasPrefix("workspace.") }) {
            return .repoLocal
        }
        if tools.isEmpty && capabilities.isEmpty {
            return .none
        }
        return .network
    }

    public var riskyCapabilities: [String] {
        (capabilities + tools.map { "tool.\($0)" }).sorted()
    }

    public var triggers: [PersonaTrigger] {
        let events = triggerNames.map {
            PersonaTrigger(kind: .event, label: $0.readableTriggerLabel, value: $0)
        }
        let schedules = scheduleNames.map {
            PersonaTrigger(kind: .schedule, label: "Scheduled \($0)", value: $0)
        }
        return [PersonaTrigger(kind: .manual, label: "Run from sidebar")] + events + schedules
    }

    public var handoffs: [PersonaHandoff] {
        handoffTargets.map {
            PersonaHandoff(name: $0, description: "Harn persona handoff target.")
        }
    }

    public var contextPacks: [PersonaContextPack] {
        contextPackNames.map {
            PersonaContextPack(name: $0, description: "Harn context pack.")
        }
    }

    public var evals: [PersonaEvalReference] {
        evalNames.map { name in
            let path = packageSource.path.map { "\($0)/evals/\(name).json" } ?? "\(name).json"
            return PersonaEvalReference(name: name, path: path)
        }
    }

    public var receipts: PersonaReceiptPolicy {
        PersonaReceiptPolicy(required: receiptPolicy == .required, redactPaths: receiptRedactPaths)
    }

    public var fixtures: [PersonaFixture] {
        fixtureOverrides ?? [defaultFixture]
    }

    public var harnPackage: PersonaHarnPackage? {
        guard let manifest = resolvedManifestPath else { return nil }
        return PersonaHarnPackage(
            manifest: manifest,
            persona: id,
            package: packageSource.package
        )
    }

    public var requiresReview: Bool {
        autonomy.privilegeRank >= PersonaAutonomy.edit.privilegeRank
            || sideEffect != .none
            || !riskyCapabilities.isEmpty
    }

    private var resolvedManifestPath: String? {
        if let manifestPath = manifestLocation?.manifestPath.trimmedNonEmpty {
            return manifestPath
        }
        if let packagePath = packageSource.path?.trimmedNonEmpty {
            return (packagePath as NSString).appendingPathComponent("harn.toml")
        }
        return nil
    }

    private var defaultFixture: PersonaFixture {
        switch id {
        case "merge_captain":
            return PersonaFixture(
                name: "smoke",
                description: "Harn package smoke fixture.",
                payload: .dict([
                    "mode": .string("fixture"),
                    "fixture_path": .string("personas/merge_captain/fixtures/github_snapshot.json"),
                    "policy_paths": .list([
                        .string("personas/merge_captain/policies/harn.json"),
                        .string("personas/merge_captain/policies/example-service.json"),
                        .string("personas/merge_captain/policies/example-app.json")
                    ]),
                    "state_root": .string(".harn/merge-captain/state"),
                    "session_id": .string("smoke"),
                    "writer_id": .string("merge_captain"),
                    "dry_run": .bool(true),
                    "sweep_id": .string("merge-captain-smoke")
                ]),
                estimatedCostCents: 2
            )
        case "review_captain":
            return PersonaFixture(
                name: "smoke",
                description: "Harn package smoke fixture.",
                payload: .dict([
                    "repo": .string("example-org/example-repo"),
                    "pr_number": .int(235),
                    "head_sha": .string("0123456789abcdef"),
                    "base_sha": .string("fedcba9876543210"),
                    "diff": .string(""),
                    "changed_files": .list([
                        .string("Sources/BurinCore/Personas/ReviewCaptainHost.swift"),
                        .string("Tests/BurinCoreTests/Personas/ReviewCaptainHostTests.swift")
                    ]),
                    "max_rounds": .int(1),
                    "dry_run": .bool(true),
                    "rubric_preset": .string("code")
                ]),
                estimatedCostCents: 1
            )
        case "oncall_captain":
            return PersonaFixture(
                name: "smoke",
                description: "Harn package smoke fixture.",
                payload: .dict([
                    "oncall_captain": .dict([
                        "service": .string("orchestrator-api"),
                        "hypothesis": .string("a deploy introduced a replay-loop regression"),
                        "symptoms": .list([
                            .string("pagerduty page"),
                            .string("error-rate spike"),
                            .string("slack escalation")
                        ]),
                        "observability_backends": .list([
                            .string("mcp:honeycomb"),
                            .string("mcp:splunk")
                        ]),
                        "human_owner": .string("primary-oncall")
                    ])
                ]),
                estimatedCostCents: 1
            )
        default:
            return PersonaFixture(
                name: "smoke",
                description: "Harn package smoke fixture.",
                payload: .dict([:]),
                estimatedCostCents: nil
            )
        }
    }
}

private extension String {
    var titleCasedIdentifier: String {
        split(separator: "_")
            .map { part in
                part.prefix(1).uppercased() + part.dropFirst()
            }
            .joined(separator: " ")
    }

    var readableTriggerLabel: String {
        replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .capitalized
    }
}
