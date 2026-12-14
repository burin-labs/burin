//
//  BurinWorkflowProposalDriver.swift
//  BurinCore
//
//  Wraps `HarnWorkflowPatchRunner` with proposal-record-aware
//  apply/reject/shadow flows. The driver is the single entrypoint
//  host/TUI/IDE surfaces share so the receipt format (and the
//  refuse-on-widening guarantee) lives in one place.
//

import Foundation

public enum BurinWorkflowProposalDecision: String, Codable, Sendable, Equatable {
    case validated  // shadow / preview only
    case applied
    case rejected
}

public struct BurinWorkflowProposalReceipt: Codable, Sendable, Equatable {
    public let schemaVersion: Int
    public let proposalId: String
    public let bundleId: String
    public let decision: BurinWorkflowProposalDecision
    public let timestamp: String
    public let report: HarnWorkflowPatchValidationReport
    public let outputBundlePath: String?
    public let reason: String?

    public init(
        proposalId: String,
        bundleId: String,
        decision: BurinWorkflowProposalDecision,
        timestamp: String,
        report: HarnWorkflowPatchValidationReport,
        outputBundlePath: String?,
        reason: String?
    ) {
        self.schemaVersion = 1
        self.proposalId = proposalId
        self.bundleId = bundleId
        self.decision = decision
        self.timestamp = timestamp
        self.report = report
        self.outputBundlePath = outputBundlePath
        self.reason = reason
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schemaVersion, proposalId, bundleId, decision, timestamp, report, outputBundlePath, reason
    }
}

public enum BurinWorkflowProposalDriverError: Error, Equatable, LocalizedError {
    case patchRejectedDueToWidening([HarnWorkflowPatchCapabilityWidening])
    case patchRejectedDueToApplyErrors([HarnWorkflowPatchApplyError])
    case bundleValidationFailed([HarnWorkflowPreviewDiagnostic])

    public var errorDescription: String? {
        switch self {
        case let .patchRejectedDueToWidening(items):
            let detail = items.map { "[\($0.kind)] \($0.detail)" }.joined(separator: "; ")
            return "Refusing to apply: patch widens parent capability ceiling: \(detail)"
        case let .patchRejectedDueToApplyErrors(items):
            let detail = items.map { "[\($0.op) #\($0.opIndex)] \($0.message)" }.joined(separator: "; ")
            return "Refusing to apply: patch could not be applied: \(detail)"
        case let .bundleValidationFailed(items):
            let detail = items.map { "\($0.renderedLocation): \($0.message)" }.joined(separator: "; ")
            return "Refusing to apply: post-patch bundle failed validation: \(detail)"
        }
    }
}

public final class BurinWorkflowProposalDriver: Sendable {
    private let runner: HarnWorkflowPatchRunner
    private let now: @Sendable () -> Date

    public init(
        runner: HarnWorkflowPatchRunner = HarnWorkflowPatchRunner(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.runner = runner
        self.now = now
    }

    /// Produce a validation report for `record` without applying.
    /// Uses `harn workflow patch validate` because that's the only patch
    /// command that accepts `--parent-ceiling`; the JSON shape is
    /// identical to `harn workflow patch preview` (both emit the full
    /// `WorkflowPatchValidationReport`, including graph export).
    public func inspect(
        record: BurinWorkflowProposalRecord,
        projectRoot: String,
        config: HarnVMConfig = HarnVMConfig(),
        timeout: TimeInterval = 10
    ) throws -> HarnWorkflowPatchValidationReport {
        try runner.validate(
            bundlePath: record.resolvedBundlePath,
            patchPath: record.resolvedPatchPath,
            parentCeilingPath: record.resolvedParentCeilingPath,
            projectRoot: projectRoot,
            config: config,
            timeout: timeout
        )
    }

    /// Apply the patch in `record` after re-validating. Refuses to
    /// apply when Harn flags ceiling widening, apply errors, or a
    /// post-patch bundle validation failure. On success persists an
    /// `applied/<timestamp>.json` receipt next to the manifest.
    public func apply(
        record: BurinWorkflowProposalRecord,
        outputBundlePath: String,
        projectRoot: String,
        config: HarnVMConfig = HarnVMConfig(),
        timeout: TimeInterval = 10,
        reason: String? = nil
    ) throws -> BurinWorkflowProposalReceipt {
        let result = try runner.apply(
            bundlePath: record.resolvedBundlePath,
            patchPath: record.resolvedPatchPath,
            outputBundlePath: outputBundlePath,
            parentCeilingPath: record.resolvedParentCeilingPath,
            projectRoot: projectRoot,
            config: config,
            timeout: timeout
        )
        let report = result.report

        if !report.capabilityDelta.widening.isEmpty {
            throw BurinWorkflowProposalDriverError.patchRejectedDueToWidening(
                report.capabilityDelta.widening
            )
        }
        if !report.applyErrors.isEmpty {
            throw BurinWorkflowProposalDriverError.patchRejectedDueToApplyErrors(report.applyErrors)
        }
        if !report.bundleValidation.valid {
            throw BurinWorkflowProposalDriverError.bundleValidationFailed(
                report.bundleValidation.errors
            )
        }

        let receipt = BurinWorkflowProposalReceipt(
            proposalId: record.manifest.id,
            bundleId: report.bundleId,
            decision: .applied,
            timestamp: timestampString(),
            report: report,
            outputBundlePath: result.outputBundlePath,
            reason: reason
        )
        try persistReceipt(receipt: receipt, record: record, subdirectory: BurinWorkflowProposalManifest.appliedDir)
        return receipt
    }

    /// Persist a `rejected/<timestamp>.json` receipt without spawning
    /// `harn workflow patch apply`. Callers that want the rejection
    /// payload to include diagnostics can pass the report from
    /// `inspect(...)`. The receipt format mirrors `apply` so downstream
    /// consumers (Workflow Inbox, audit logs) can treat both decisions
    /// uniformly.
    @discardableResult
    public func reject(
        record: BurinWorkflowProposalRecord,
        report: HarnWorkflowPatchValidationReport?,
        reason: String?
    ) throws -> BurinWorkflowProposalReceipt {
        let bundleId = report?.bundleId ?? record.manifest.id
        let placeholderReport = report ?? Self.placeholderReport(record: record)
        let receipt = BurinWorkflowProposalReceipt(
            proposalId: record.manifest.id,
            bundleId: bundleId,
            decision: .rejected,
            timestamp: timestampString(),
            report: placeholderReport,
            outputBundlePath: nil,
            reason: reason
        )
        try persistReceipt(receipt: receipt, record: record, subdirectory: BurinWorkflowProposalManifest.rejectedDir)
        return receipt
    }

    private func persistReceipt(
        receipt: BurinWorkflowProposalReceipt,
        record: BurinWorkflowProposalRecord,
        subdirectory: String
    ) throws {
        let directory = (record.directory as NSString).appendingPathComponent(subdirectory)
        try FileManager.default.createDirectory(
            atPath: directory,
            withIntermediateDirectories: true
        )
        let path = (directory as NSString).appendingPathComponent("\(receipt.timestamp).json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(receipt)
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    private func timestampString() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: now())
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
    }

    private static func placeholderReport(
        record: BurinWorkflowProposalRecord
    ) -> HarnWorkflowPatchValidationReport {
        HarnWorkflowPatchValidationReport(
            schemaVersion: 1,
            patchId: record.manifest.id,
            bundleId: "",
            valid: false,
            applyErrors: [],
            bundleValidation: HarnWorkflowPreviewValidation(
                valid: false,
                bundleId: "",
                workflowId: "",
                graphDigest: "",
                errors: [],
                warnings: []
            ),
            graphDiff: HarnWorkflowPatchGraphDiff(
                addedNodes: [],
                addedEdges: [],
                updatedNodes: [],
                updatedCapsules: [],
                policyFieldsChanged: []
            ),
            capabilityDelta: HarnWorkflowPatchCapabilityDelta(
                before: emptyPolicy,
                after: emptyPolicy,
                parent: nil,
                addedTools: [],
                addedCapabilities: [:],
                raisedSideEffectLevel: nil,
                addedWorkspaceRoots: [],
                addedConnectorScopes: [:],
                addedCommandGates: [],
                raisedAutonomyTier: nil,
                widening: []
            ),
            graphExport: HarnWorkflowPatchGraphExport(
                schemaVersion: 1,
                graphId: "",
                graphDigest: "",
                mermaid: nil,
                nodes: [],
                edges: []
            )
        )
    }

    private static let emptyPolicy = HarnWorkflowCapabilityPolicy(
        tools: [],
        capabilities: [:],
        workspaceRoots: [],
        sideEffectLevel: nil,
        recursionLimit: nil
    )
}
