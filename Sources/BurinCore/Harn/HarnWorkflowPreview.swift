import Foundation

public struct HarnWorkflowPreview: Codable, Sendable, Equatable {
    public let schemaVersion: Int
    public let bundleId: String
    public let bundleVersion: String
    public let workflowId: String
    public let workflowVersion: Int
    public let graphDigest: String
    public let validation: HarnWorkflowPreviewValidation
    public let triggers: [HarnWorkflowPreviewTrigger]
    public let connectors: [HarnWorkflowPreviewConnector]
    public let environment: HarnWorkflowPreviewEnvironment
    public let nodes: [HarnWorkflowPreviewNode]
    public let edges: [HarnWorkflowPreviewEdge]
    /// Pass-through of the signed bundle's `metadata` map. The extension
    /// ecosystem reads the `contributes` and `extension` keys from here (see
    /// `contributions` / `extensionIdentity`).
    public let metadata: [String: JSONValue]?

    public init(
        schemaVersion: Int,
        bundleId: String,
        bundleVersion: String,
        workflowId: String,
        workflowVersion: Int,
        graphDigest: String,
        validation: HarnWorkflowPreviewValidation,
        triggers: [HarnWorkflowPreviewTrigger],
        connectors: [HarnWorkflowPreviewConnector],
        environment: HarnWorkflowPreviewEnvironment,
        nodes: [HarnWorkflowPreviewNode],
        edges: [HarnWorkflowPreviewEdge],
        metadata: [String: JSONValue]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.bundleId = bundleId
        self.bundleVersion = bundleVersion
        self.workflowId = workflowId
        self.workflowVersion = workflowVersion
        self.graphDigest = graphDigest
        self.validation = validation
        self.triggers = triggers
        self.connectors = connectors
        self.environment = environment
        self.nodes = nodes
        self.edges = edges
        self.metadata = metadata
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schemaVersion, bundleId, bundleVersion, workflowId, workflowVersion, graphDigest, validation,
            triggers, connectors, environment, nodes, edges, metadata
    }

    /// Host-surface contributions declared by this bundle's `[[contributes]]`
    /// block, decoded from the signed bundle metadata.
    public var contributions: [Contribution] {
        guard case let .array(items)? = metadata?["contributes"] else { return [] }
        return items.compactMap(Contribution.init(json:))
    }

    /// Publisher identity + declared permission set, if this bundle is an
    /// extension (i.e. carries an `extension` metadata object).
    public var extensionIdentity: ExtensionIdentity? {
        guard let object = metadata?["extension"] else { return nil }
        return ExtensionIdentity(json: object)
    }

    /// Whether this bundle contributes any host-surface extension points.
    public var isExtension: Bool {
        !contributions.isEmpty || extensionIdentity != nil
    }

    public var sortedNodes: [HarnWorkflowPreviewNode] {
        nodes.sorted { lhs, rhs in
            if lhs.id == validation.entryNodeHint {
                return true
            }
            if rhs.id == validation.entryNodeHint {
                return false
            }
            return lhs.id.localizedStandardCompare(rhs.id) == .orderedAscending
        }
    }

    public var diagnostics: [HarnWorkflowPreviewDiagnostic] {
        validation.errors + validation.warnings
    }

    public var diagnosticsByNode: [String: [HarnWorkflowPreviewDiagnostic]] {
        Dictionary(grouping: diagnostics.compactMap { diagnostic -> (String, HarnWorkflowPreviewDiagnostic)? in
            guard let nodeID = diagnostic.nodeId, !nodeID.isEmpty else { return nil }
            return (nodeID, diagnostic)
        }, by: \.0).mapValues { pairs in
            pairs.map(\.1)
        }
    }

    public func compactText() -> String {
        var lines: [String] = [
            "Workflow \(bundleId) \(bundleVersion)",
            "Graph \(workflowId) v\(workflowVersion) \(graphDigest)",
            validation.valid ? "Validation: valid" : "Validation: invalid"
        ]

        if !validation.errors.isEmpty || !validation.warnings.isEmpty {
            lines.append("")
            lines.append("Diagnostics")
            lines.append(contentsOf: validation.errors.map { "- error \($0.renderedLocation): \($0.message)" })
            lines.append(contentsOf: validation.warnings.map { "- warning \($0.renderedLocation): \($0.message)" })
        }

        if !triggers.isEmpty {
            lines.append("")
            lines.append("Triggers")
            lines.append(contentsOf: triggers.map { "- \($0.summary)" })
        }

        lines.append("")
        lines.append("Nodes")
        for node in sortedNodes {
            let outgoing = node.outgoing.isEmpty ? "terminal" : node.outgoing.joined(separator: ", ")
            let capsule = node.promptCapsule.map { ", prompt \($0)" } ?? ""
            let triggerText = node.triggerIds.isEmpty ? "" : ", triggers \(node.triggerIds.joined(separator: ", "))"
            lines.append("- \(node.id) [\(node.category.displayName)] \(node.displayLabel) -> \(outgoing)\(triggerText)\(capsule)")
        }

        if !connectors.isEmpty {
            lines.append("")
            lines.append("Connectors")
            lines.append(contentsOf: connectors.map { "- \($0.summary)" })
        }

        let environmentSummary = environment.summary
        if !environmentSummary.isEmpty {
            lines.append("")
            lines.append("Environment")
            lines.append(contentsOf: environmentSummary.map { "- \($0)" })
        }

        return lines.joined(separator: "\n")
    }

    public func mermaid() -> String {
        var lines = ["flowchart TD"]
        for node in sortedNodes {
            let identifier = Self.mermaidIdentifier(node.id)
            lines.append("  \(identifier)[\"\(Self.escapeMermaidLabel(node.mermaidLabel))\"]")
        }
        for edge in edges.sorted() {
            let from = Self.mermaidIdentifier(edge.from)
            let to = Self.mermaidIdentifier(edge.to)
            if let label = edge.branch ?? edge.label, !label.isEmpty {
                lines.append("  \(from) -->|\"\(Self.escapeMermaidLabel(label))\"| \(to)")
            } else {
                lines.append("  \(from) --> \(to)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func mermaidIdentifier(_ value: String) -> String {
        let safe = value.map { character in
            character.isLetter || character.isNumber ? character : "_"
        }
        let text = String(safe)
        guard let first = text.first, first.isLetter else {
            return "n_\(text)"
        }
        return text
    }

    private static func escapeMermaidLabel(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
    }
}

public struct HarnWorkflowPreviewValidation: Codable, Sendable, Equatable {
    public let valid: Bool
    public let bundleId: String
    public let workflowId: String
    public let graphDigest: String
    public let errors: [HarnWorkflowPreviewDiagnostic]
    public let warnings: [HarnWorkflowPreviewDiagnostic]

    public init(
        valid: Bool,
        bundleId: String,
        workflowId: String,
        graphDigest: String,
        errors: [HarnWorkflowPreviewDiagnostic],
        warnings: [HarnWorkflowPreviewDiagnostic]
    ) {
        self.valid = valid
        self.bundleId = bundleId
        self.workflowId = workflowId
        self.graphDigest = graphDigest
        self.errors = errors
        self.warnings = warnings
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case valid, bundleId, workflowId, graphDigest, errors, warnings
    }

    var entryNodeHint: String? {
        nil
    }
}

public struct HarnWorkflowPreviewDiagnostic: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(severity):\(path):\(message):\(nodeId ?? "")" }
    public let severity: String
    public let path: String
    public let message: String
    public let nodeId: String?

    public init(severity: String, path: String, message: String, nodeId: String?) {
        self.severity = severity
        self.path = path
        self.message = message
        self.nodeId = nodeId
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case severity, path, message, nodeId }

    public var renderedLocation: String {
        if let nodeId, !nodeId.isEmpty {
            return "\(path) node \(nodeId)"
        }
        return path.isEmpty ? "workflow" : path
    }
}

public struct HarnWorkflowPreviewTrigger: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: String
    public let provider: String?
    public let events: [String]
    public let schedule: String?
    public let delay: String?
    public let webhookPath: String?
    public let mcpTool: String?
    public let resumeKey: String?
    public let nodeId: String?
    public let metadata: [String: String]

    public init(
        id: String,
        kind: String,
        provider: String?,
        events: [String],
        schedule: String?,
        delay: String?,
        webhookPath: String?,
        mcpTool: String?,
        resumeKey: String?,
        nodeId: String?,
        metadata: [String: String]
    ) {
        self.id = id
        self.kind = kind
        self.provider = provider
        self.events = events
        self.schedule = schedule
        self.delay = delay
        self.webhookPath = webhookPath
        self.mcpTool = mcpTool
        self.resumeKey = resumeKey
        self.nodeId = nodeId
        self.metadata = metadata
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case id, kind, provider, events, schedule, delay, webhookPath, mcpTool, resumeKey, nodeId, metadata
    }

    public var summary: String {
        var parts = ["\(id) [\(kind)]"]
        if let provider, !provider.isEmpty {
            parts.append(provider)
        }
        if !events.isEmpty {
            parts.append(events.joined(separator: ", "))
        }
        if let schedule, !schedule.isEmpty {
            parts.append(schedule)
        }
        if let delay, !delay.isEmpty {
            parts.append(delay)
        }
        if let nodeId, !nodeId.isEmpty {
            parts.append("node \(nodeId)")
        }
        return parts.metadataJoined()
    }
}

public struct HarnWorkflowPreviewConnector: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let providerId: String
    public let scopes: [String]
    public let setupRequired: Bool
    public let statusRequired: Bool

    public init(
        id: String,
        providerId: String,
        scopes: [String],
        setupRequired: Bool,
        statusRequired: Bool
    ) {
        self.id = id
        self.providerId = providerId
        self.scopes = scopes
        self.setupRequired = setupRequired
        self.statusRequired = statusRequired
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case id, providerId, scopes, setupRequired, statusRequired }

    public var summary: String {
        var details: [String] = []
        if setupRequired {
            details.append("setup")
        }
        if statusRequired {
            details.append("status")
        }
        if !scopes.isEmpty {
            details.append(scopes.joined(separator: ", "))
        }
        return details.isEmpty ? "\(id) (\(providerId))" : "\(id) (\(providerId)), \(details.metadataJoined())"
    }
}

public struct HarnWorkflowPreviewEnvironment: Codable, Sendable, Equatable {
    public let repoSetupProfile: String?
    public let worktreePolicy: String
    public let commandGates: [String]

    public init(repoSetupProfile: String?, worktreePolicy: String, commandGates: [String]) {
        self.repoSetupProfile = repoSetupProfile
        self.worktreePolicy = worktreePolicy
        self.commandGates = commandGates
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case repoSetupProfile, worktreePolicy, commandGates }

    public var summary: [String] {
        var lines: [String] = []
        if let repoSetupProfile, !repoSetupProfile.isEmpty {
            lines.append("setup profile \(repoSetupProfile)")
        }
        if !worktreePolicy.isEmpty {
            lines.append("worktree policy \(worktreePolicy)")
        }
        if !commandGates.isEmpty {
            lines.append("command gates \(commandGates.joined(separator: ", "))")
        }
        return lines
    }
}

public struct HarnWorkflowPreviewNode: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: String
    public let label: String?
    public let promptCapsule: String?
    public let triggerIds: [String]
    public let outgoing: [String]

    public init(
        id: String,
        kind: String,
        label: String?,
        promptCapsule: String?,
        triggerIds: [String],
        outgoing: [String]
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.promptCapsule = promptCapsule
        self.triggerIds = triggerIds
        self.outgoing = outgoing
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case id, kind, label, promptCapsule, triggerIds, outgoing }

    public var displayLabel: String {
        guard let label, !label.isEmpty else { return id }
        return label
    }

    public var mermaidLabel: String {
        "\(displayLabel)\\n\(category.displayName)"
    }

    public var category: HarnWorkflowPreviewNodeCategory {
        HarnWorkflowPreviewNodeCategory(kind: kind, outgoing: outgoing)
    }
}

public enum HarnWorkflowPreviewNodeCategory: String, Sendable, Equatable {
    case trigger
    case action
    case agent
    case subagent
    case wait
    case approval
    case connector
    case notification
    case dlq
    case catchup
    case terminal
    case verification
    case other

    init(kind: String, outgoing: [String]) {
        switch kind.replacingOccurrences(of: "-", with: "_").lowercased() {
        case "trigger":
            self = .trigger
        case "action":
            self = .action
        case "stage", "agent":
            self = .agent
        case "subagent", "sub_agent", "worker":
            self = .subagent
        case "wait", "waitpoint", "delay", "sleep":
            self = .wait
        case "approval", "hitl", "human_approval":
            self = .approval
        case "connector", "connector_call":
            self = .connector
        case "notification", "notify":
            self = .notification
        case "dlq", "dead_letter", "dead_letter_queue":
            self = .dlq
        case "catchup", "catch_up":
            self = .catchup
        case "terminal", "end", "finish":
            self = .terminal
        case "verify", "verification":
            self = .verification
        default:
            self = outgoing.isEmpty ? .terminal : .other
        }
    }

    public var displayName: String {
        switch self {
        case .trigger: return "Trigger"
        case .action: return "Action"
        case .agent: return "Agent"
        case .subagent: return "Subagent"
        case .wait: return "Wait"
        case .approval: return "Approval"
        case .connector: return "Connector"
        case .notification: return "Notification"
        case .dlq: return "DLQ"
        case .catchup: return "Catch-up"
        case .terminal: return "Terminal"
        case .verification: return "Verification"
        case .other: return "Other"
        }
    }
}

public struct HarnWorkflowPreviewEdge: Codable, Sendable, Equatable, Comparable {
    public let from: String
    public let to: String
    public let branch: String?
    public let label: String?

    public init(from: String, to: String, branch: String?, label: String?) {
        self.from = from
        self.to = to
        self.branch = branch
        self.label = label
    }

    public static func < (lhs: HarnWorkflowPreviewEdge, rhs: HarnWorkflowPreviewEdge) -> Bool {
        [lhs.from, lhs.to, lhs.branch ?? "", lhs.label ?? ""].joined(separator: "\u{0}")
            < [rhs.from, rhs.to, rhs.branch ?? "", rhs.label ?? ""].joined(separator: "\u{0}")
    }
}
