//
//  HarnWorkflowPatchProposal.swift
//  BurinCore
//
//  Codable mirror of `harn workflow patch validate|preview --json` output.
//  Burin is a thin host: it decodes Harn's report and renders graph diff,
//  apply errors, bundle diagnostics, and capability deltas. It never
//  interprets bundles or recomputes the diff locally.
//

import Foundation

/// Top-level report emitted by `harn workflow patch {validate,preview} --json`.
public struct HarnWorkflowPatchValidationReport: Codable, Sendable, Equatable {
    public let schemaVersion: Int
    public let patchId: String
    public let bundleId: String
    public let valid: Bool
    public let applyErrors: [HarnWorkflowPatchApplyError]
    public let bundleValidation: HarnWorkflowPreviewValidation
    public let graphDiff: HarnWorkflowPatchGraphDiff
    public let capabilityDelta: HarnWorkflowPatchCapabilityDelta
    public let graphExport: HarnWorkflowPatchGraphExport

    public init(
        schemaVersion: Int,
        patchId: String,
        bundleId: String,
        valid: Bool,
        applyErrors: [HarnWorkflowPatchApplyError],
        bundleValidation: HarnWorkflowPreviewValidation,
        graphDiff: HarnWorkflowPatchGraphDiff,
        capabilityDelta: HarnWorkflowPatchCapabilityDelta,
        graphExport: HarnWorkflowPatchGraphExport
    ) {
        self.schemaVersion = schemaVersion
        self.patchId = patchId
        self.bundleId = bundleId
        self.valid = valid
        self.applyErrors = applyErrors
        self.bundleValidation = bundleValidation
        self.graphDiff = graphDiff
        self.capabilityDelta = capabilityDelta
        self.graphExport = graphExport
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schemaVersion, patchId, bundleId, valid, applyErrors, bundleValidation, graphDiff,
            capabilityDelta, graphExport
    }

    /// True if Harn flagged any capability-ceiling widening. Hosts must
    /// refuse to apply the patch in this case — the patch loop is meant
    /// to author *bounded* changes.
    public var widensParentCeiling: Bool {
        !capabilityDelta.widening.isEmpty
    }

    /// Compact, plain-text summary of the report. Stable enough to use in
    /// host/TUI output and snapshot tests.
    public func compactText() -> String {
        var lines: [String] = [
            "Workflow patch \(patchId) → bundle \(bundleId)",
            valid ? "Status: valid" : "Status: invalid",
            "Bundle validation: \(bundleValidation.valid ? "valid" : "invalid"), graph \(bundleValidation.graphDigest)"
        ]

        if !applyErrors.isEmpty {
            lines.append("")
            lines.append("Apply errors")
            lines.append(contentsOf: applyErrors.map { error in
                "- [\(error.op) #\(error.opIndex)] \(error.path): \(error.message)"
            })
        }

        let bundleDiagnostics = bundleValidation.errors + bundleValidation.warnings
        if !bundleDiagnostics.isEmpty {
            lines.append("")
            lines.append("Bundle diagnostics")
            lines.append(contentsOf: bundleValidation.errors.map { "- error \($0.renderedLocation): \($0.message)" })
            lines.append(contentsOf: bundleValidation.warnings.map { "- warning \($0.renderedLocation): \($0.message)" })
        }

        let diffLines = graphDiff.summaryLines
        if !diffLines.isEmpty {
            lines.append("")
            lines.append("Graph diff")
            lines.append(contentsOf: diffLines.map { "- \($0)" })
        }

        if widensParentCeiling {
            lines.append("")
            lines.append("Capability widening (REJECTED)")
            lines.append(contentsOf: capabilityDelta.widening.map { "- [\($0.kind)] \($0.detail)" })
        } else {
            let deltaLines = capabilityDelta.summaryLines
            if !deltaLines.isEmpty {
                lines.append("")
                lines.append("Capability delta")
                lines.append(contentsOf: deltaLines.map { "- \($0)" })
            }
        }

        return lines.joined(separator: "\n")
    }
}

/// One entry in `apply_errors` — surfaces a problem applying the patch
/// to the bundle (e.g. duplicate node id, missing edge target).
public struct HarnWorkflowPatchApplyError: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(opIndex):\(op):\(path):\(message)" }
    public let severity: String
    public let opIndex: Int
    public let op: String
    public let path: String
    public let message: String
    public let nodeId: String?

    public init(severity: String, opIndex: Int, op: String, path: String, message: String, nodeId: String?) {
        self.severity = severity
        self.opIndex = opIndex
        self.op = op
        self.path = path
        self.message = message
        self.nodeId = nodeId
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case severity, opIndex, op, path, message, nodeId }
}

/// Structural diff between the pre- and post-patch bundles. Burin
/// surfaces this verbatim — no local diff recomputation.
public struct HarnWorkflowPatchGraphDiff: Codable, Sendable, Equatable {
    public let addedNodes: [String]
    public let addedEdges: [HarnWorkflowPreviewEdge]
    public let updatedNodes: [String]
    public let updatedCapsules: [String]
    public let policyFieldsChanged: [String]

    public init(
        addedNodes: [String],
        addedEdges: [HarnWorkflowPreviewEdge],
        updatedNodes: [String],
        updatedCapsules: [String],
        policyFieldsChanged: [String]
    ) {
        self.addedNodes = addedNodes
        self.addedEdges = addedEdges
        self.updatedNodes = updatedNodes
        self.updatedCapsules = updatedCapsules
        self.policyFieldsChanged = policyFieldsChanged
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case addedNodes, addedEdges, updatedNodes, updatedCapsules, policyFieldsChanged
    }

    public var isEmpty: Bool {
        addedNodes.isEmpty
            && addedEdges.isEmpty
            && updatedNodes.isEmpty
            && updatedCapsules.isEmpty
            && policyFieldsChanged.isEmpty
    }

    public var summaryLines: [String] {
        var out: [String] = []
        if !addedNodes.isEmpty {
            out.append("added nodes: \(addedNodes.joined(separator: ", "))")
        }
        for edge in addedEdges {
            let branch = edge.branch.map { " [\($0)]" } ?? ""
            out.append("added edge: \(edge.from) → \(edge.to)\(branch)")
        }
        if !updatedNodes.isEmpty {
            out.append("updated nodes: \(updatedNodes.joined(separator: ", "))")
        }
        if !updatedCapsules.isEmpty {
            out.append("updated capsules: \(updatedCapsules.joined(separator: ", "))")
        }
        if !policyFieldsChanged.isEmpty {
            out.append("policy fields: \(policyFieldsChanged.joined(separator: ", "))")
        }
        return out
    }
}

/// Capability-ceiling delta between the pre- and post-patch bundles,
/// optionally clamped against a parent ceiling supplied to
/// `harn workflow patch validate --parent-ceiling`.
public struct HarnWorkflowPatchCapabilityDelta: Codable, Sendable, Equatable {
    public let before: HarnWorkflowCapabilityPolicy
    public let after: HarnWorkflowCapabilityPolicy
    public let parent: HarnWorkflowCapabilityPolicy?
    public let addedTools: [String]
    public let addedCapabilities: [String: [String]]
    public let raisedSideEffectLevel: String?
    public let addedWorkspaceRoots: [String]
    public let addedConnectorScopes: [String: [String]]
    public let addedCommandGates: [String]
    public let raisedAutonomyTier: String?
    public let widening: [HarnWorkflowPatchCapabilityWidening]

    public init(
        before: HarnWorkflowCapabilityPolicy,
        after: HarnWorkflowCapabilityPolicy,
        parent: HarnWorkflowCapabilityPolicy?,
        addedTools: [String],
        addedCapabilities: [String: [String]],
        raisedSideEffectLevel: String?,
        addedWorkspaceRoots: [String],
        addedConnectorScopes: [String: [String]],
        addedCommandGates: [String],
        raisedAutonomyTier: String?,
        widening: [HarnWorkflowPatchCapabilityWidening]
    ) {
        self.before = before
        self.after = after
        self.parent = parent
        self.addedTools = addedTools
        self.addedCapabilities = addedCapabilities
        self.raisedSideEffectLevel = raisedSideEffectLevel
        self.addedWorkspaceRoots = addedWorkspaceRoots
        self.addedConnectorScopes = addedConnectorScopes
        self.addedCommandGates = addedCommandGates
        self.raisedAutonomyTier = raisedAutonomyTier
        self.widening = widening
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case before, after, parent, addedTools, addedCapabilities, raisedSideEffectLevel, addedWorkspaceRoots,
            addedConnectorScopes, addedCommandGates, raisedAutonomyTier, widening
    }

    public var summaryLines: [String] {
        var out: [String] = []
        if !addedTools.isEmpty {
            out.append("added tools: \(addedTools.joined(separator: ", "))")
        }
        for key in addedCapabilities.keys.sorted() where !(addedCapabilities[key] ?? []).isEmpty {
            let scopes = addedCapabilities[key, default: []].joined(separator: ", ")
            out.append("added capability \(key): \(scopes)")
        }
        if let raisedSideEffectLevel {
            out.append("raised side-effect level: \(before.sideEffectLevel ?? "none") → \(raisedSideEffectLevel)")
        }
        if !addedWorkspaceRoots.isEmpty {
            out.append("added workspace roots: \(addedWorkspaceRoots.joined(separator: ", "))")
        }
        for key in addedConnectorScopes.keys.sorted() where !(addedConnectorScopes[key] ?? []).isEmpty {
            let scopes = addedConnectorScopes[key, default: []].joined(separator: ", ")
            out.append("added connector \(key): \(scopes)")
        }
        if !addedCommandGates.isEmpty {
            out.append("added command gates: \(addedCommandGates.joined(separator: ", "))")
        }
        if let raisedAutonomyTier {
            out.append("raised autonomy tier: \(raisedAutonomyTier)")
        }
        return out
    }
}

/// One entry in `capability_delta.widening` — Harn's per-axis report of
/// where the patch exceeds the parent ceiling. Stable `kind`s (as of
/// harn 0.8.6) include `tool`, `capability`, `side_effect_level`,
/// `workspace_root`, `connector_scope`, `command_gate`, `autonomy_tier`.
public struct HarnWorkflowPatchCapabilityWidening: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(kind):\(detail)" }
    public let kind: String
    public let detail: String

    public init(kind: String, detail: String) {
        self.kind = kind
        self.detail = detail
    }
}

/// Subset of Harn's `CapabilityPolicy` JSON the Burin host actually
/// renders. Richer fields (`tool_arg_constraints`, `tool_annotations`)
/// stay opaque — surfacing them is the model surface's job, not the
/// review/apply UI's.
public struct HarnWorkflowCapabilityPolicy: Codable, Sendable, Equatable {
    public let tools: [String]
    public let capabilities: [String: [String]]
    public let workspaceRoots: [String]
    public let sideEffectLevel: String?
    public let recursionLimit: Int?

    public init(
        tools: [String],
        capabilities: [String: [String]],
        workspaceRoots: [String],
        sideEffectLevel: String?,
        recursionLimit: Int?
    ) {
        self.tools = tools
        self.capabilities = capabilities
        self.workspaceRoots = workspaceRoots
        self.sideEffectLevel = sideEffectLevel
        self.recursionLimit = recursionLimit
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case tools, capabilities, workspaceRoots, sideEffectLevel, recursionLimit
    }
}

/// Subset of `harn workflow patch validate --json`'s `graph_export`
/// that Burin renders directly. The full normalized graph (with
/// editable_fields, metadata, per-node diagnostics) round-trips as
/// opaque JSON inside `nodes` so future surfaces can read it without
/// another schema bump.
public struct HarnWorkflowPatchGraphExport: Codable, Sendable, Equatable {
    public let schemaVersion: Int
    public let graphId: String
    public let graphDigest: String
    public let mermaid: String?
    public let nodes: [HarnWorkflowPatchGraphNode]
    public let edges: [HarnWorkflowPreviewEdge]

    public init(
        schemaVersion: Int,
        graphId: String,
        graphDigest: String,
        mermaid: String?,
        nodes: [HarnWorkflowPatchGraphNode],
        edges: [HarnWorkflowPreviewEdge]
    ) {
        self.schemaVersion = schemaVersion
        self.graphId = graphId
        self.graphDigest = graphDigest
        self.mermaid = mermaid
        self.nodes = nodes
        self.edges = edges
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schemaVersion, graphId, graphDigest, mermaid, nodes, edges
    }
}

/// One node from `graph_export.nodes`. Only the identity/label fields
/// are decoded; everything else (editable_fields, metadata) round-trips
/// through `JSONDecoder` ignoring unknown keys, which is the default.
public struct HarnWorkflowPatchGraphNode: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let nodeType: String
    public let label: String?
    public let workflowNodeId: String?
    public let triggerId: String?
    public let connectorId: String?

    public init(
        id: String,
        nodeType: String,
        label: String?,
        workflowNodeId: String?,
        triggerId: String?,
        connectorId: String?
    ) {
        self.id = id
        self.nodeType = nodeType
        self.label = label
        self.workflowNodeId = workflowNodeId
        self.triggerId = triggerId
        self.connectorId = connectorId
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case id, nodeType, label, workflowNodeId, triggerId, connectorId
    }
}
