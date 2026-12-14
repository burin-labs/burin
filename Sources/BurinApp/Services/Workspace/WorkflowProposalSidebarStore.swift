//
//  WorkflowProposalSidebarStore.swift
//  burin
//
//  Sidebar-side state for agent-authored Harn workflow patch proposals.
//  Discovery uses BurinWorkflowProposalImporter; review/apply/reject
//  drives BurinWorkflowProposalDriver. The store stays a thin host:
//  validation, graph diff, and capability deltas are computed by Harn
//  and surfaced verbatim through HarnWorkflowPatchValidationReport.
//

import BurinCore
import Foundation
import os

@MainActor
final class WorkflowProposalSidebarStore: ObservableObject {
    struct ProposalSummary: Identifiable, Equatable {
        let id: String
        let directory: String
        let title: String
        let summary: String?
        let manifest: BurinWorkflowProposalManifest
    }

    @Published private(set) var proposals: [ProposalSummary] = []
    @Published private(set) var isWorking = false
    @Published private(set) var lastError: String?
    @Published private(set) var reportsByProposalID: [String: HarnWorkflowPatchValidationReport] = [:]

    private let driver: BurinWorkflowProposalDriver
    private let runner: HarnWorkflowPatchRunner
    private var projectRoot: String?
    private static let logger = Logger(subsystem: "com.burin.code", category: "WorkflowProposalSidebar")

    init(
        driver: BurinWorkflowProposalDriver = BurinWorkflowProposalDriver(),
        runner: HarnWorkflowPatchRunner = HarnWorkflowPatchRunner()
    ) {
        self.driver = driver
        self.runner = runner
    }

    func bind(projectRoot: String) {
        self.projectRoot = projectRoot
        refresh()
    }

    func refresh() {
        guard let projectRoot else {
            proposals = []
            return
        }
        let directories = BurinWorkflowProposalImporter.discover(projectRoot: projectRoot)
        var summaries: [ProposalSummary] = []
        for directory in directories {
            do {
                let record = try BurinWorkflowProposalImporter.read(
                    directory: directory,
                    projectRoot: projectRoot
                )
                summaries.append(ProposalSummary(
                    id: record.manifest.id,
                    directory: record.directory,
                    title: record.manifest.title.isEmpty ? record.manifest.id : record.manifest.title,
                    summary: record.manifest.summary,
                    manifest: record.manifest
                ))
            } catch {
                Self.logger.error("Failed to load proposal at \(directory): \(error.localizedDescription)")
            }
        }
        // Stable order — id sort gives the user a predictable list across refreshes.
        proposals = summaries.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    /// Run `harn workflow patch validate` against `proposal` and cache
    /// the report so the detail pane can render diff/diagnostics/widening.
    func loadReport(for proposal: ProposalSummary) async {
        guard let projectRoot else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            let record = try BurinWorkflowProposalImporter.read(
                directory: proposal.directory,
                projectRoot: projectRoot
            )
            let report = try driver.inspect(record: record, projectRoot: projectRoot)
            reportsByProposalID[proposal.id] = report
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Apply the patch through `BurinWorkflowProposalDriver`; refuses
    /// when Harn flags ceiling widening, apply errors, or post-patch
    /// validation failure. Returns the resulting receipt or nil when
    /// the apply was refused (see `lastError`).
    @discardableResult
    func apply(
        _ proposal: ProposalSummary,
        outputBundlePath: String? = nil,
        reason: String? = nil
    ) async -> BurinWorkflowProposalReceipt? {
        guard let projectRoot else { return nil }
        isWorking = true
        defer { isWorking = false }
        do {
            let record = try BurinWorkflowProposalImporter.read(
                directory: proposal.directory,
                projectRoot: projectRoot
            )
            let outputPath = outputBundlePath ?? defaultOutputBundlePath(for: record, projectRoot: projectRoot)
            let receipt = try driver.apply(
                record: record,
                outputBundlePath: outputPath,
                projectRoot: projectRoot,
                reason: reason
            )
            lastError = nil
            // Refresh inventory so consumers see new applied receipts.
            refresh()
            return receipt
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func reject(_ proposal: ProposalSummary, reason: String?) async -> BurinWorkflowProposalReceipt? {
        guard let projectRoot else { return nil }
        isWorking = true
        defer { isWorking = false }
        do {
            let record = try BurinWorkflowProposalImporter.read(
                directory: proposal.directory,
                projectRoot: projectRoot
            )
            let report = reportsByProposalID[proposal.id]
                ?? (try? driver.inspect(record: record, projectRoot: projectRoot))
            let receipt = try driver.reject(record: record, report: report, reason: reason)
            lastError = nil
            return receipt
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    private func defaultOutputBundlePath(
        for record: BurinWorkflowProposalRecord,
        projectRoot: String
    ) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let stamp = formatter.string(from: Date())
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
        let appliedDir = (record.directory as NSString).appendingPathComponent(
            BurinWorkflowProposalManifest.appliedDir
        )
        return (appliedDir as NSString).appendingPathComponent("\(stamp).bundle.json")
    }
}
