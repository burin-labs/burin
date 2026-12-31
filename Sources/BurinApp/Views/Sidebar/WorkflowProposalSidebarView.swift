//
//  WorkflowProposalSidebarView.swift
//  burin
//
//  Sidebar surface for agent-authored Harn workflow patch proposals.
//  Listing, graph diff, capability delta, and apply/reject controls all
//  defer to Harn-owned data via WorkflowProposalSidebarStore. This view
//  never edits the patch JSON or recomputes the diff locally.
//

import BurinCore
import SwiftUI

struct WorkflowProposalSidebarView: View {
    @ObservedObject var store: WorkflowProposalSidebarStore
    @State private var selectedProposalID: String?
    @State private var rejectReason: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Proposed workflow changes")
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                Spacer()
                Button("Refresh") { store.refresh() }
                    .buttonStyle(.burinStandard)
                    .controlSize(.small)
            }

            if let lastError = store.lastError {
                Text(lastError)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(BurinColors.surfaceSubtle)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if store.proposals.isEmpty {
                Text("No agent-authored workflow proposals waiting for review.")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(BurinColors.surfaceSubtle)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                ForEach(store.proposals) { proposal in
                    proposalCard(proposal)
                }
            }
        }
    }

    @ViewBuilder
    private func proposalCard(_ proposal: WorkflowProposalSidebarStore.ProposalSummary) -> some View {
        let report = store.reportsByProposalID[proposal.id]
        let isExpanded = selectedProposalID == proposal.id
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(proposal.title)
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                Spacer()
                if let report {
                    statusPill(valid: report.valid, widening: report.widensParentCeiling)
                }
            }
            if let summary = proposal.summary, !summary.isEmpty {
                Text(summary)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }
            Text(proposal.directory)
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            HStack(spacing: 6) {
                Button(isExpanded ? "Hide details" : "Inspect") {
                    if isExpanded {
                        selectedProposalID = nil
                    } else {
                        selectedProposalID = proposal.id
                        Task { await store.loadReport(for: proposal) }
                    }
                }
                .buttonStyle(.burinStandard)
                .controlSize(.small)

                Button("Apply") {
                    Task { _ = await store.apply(proposal, reason: nil) }
                }
                .buttonStyle(.burinPrimary)
                .controlSize(.small)
                .disabled(store.isWorking || (report?.widensParentCeiling ?? false))

                Button("Reject") {
                    let reason = rejectReason.isEmpty ? nil : rejectReason
                    Task { _ = await store.reject(proposal, reason: reason) }
                }
                .buttonStyle(.burinStandard)
                .controlSize(.small)
                .disabled(store.isWorking)
            }

            if isExpanded, let report {
                Divider()
                reportDetails(report)
            }
        }
        .padding(10)
        .background(BurinColors.surfaceSubtle)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder
    private func reportDetails(_ report: HarnWorkflowPatchValidationReport) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if !report.applyErrors.isEmpty {
                Text("Apply errors")
                    .font(.burin(BurinFontSize.caption, weight: .semibold))
                ForEach(report.applyErrors) { error in
                    Text("- [\(error.op) #\(error.opIndex)] \(error.message)")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.red)
                }
            }

            if report.widensParentCeiling {
                Text("Capability widening (REJECTED)")
                    .font(.burin(BurinFontSize.caption, weight: .semibold))
                    .foregroundColor(.red)
                ForEach(report.capabilityDelta.widening) { item in
                    Text("- [\(item.kind)] \(item.detail)")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.red)
                }
            }

            let diffLines = report.graphDiff.summaryLines
            if !diffLines.isEmpty {
                Text("Graph diff")
                    .font(.burin(BurinFontSize.caption, weight: .semibold))
                ForEach(diffLines, id: \.self) { line in
                    Text("- \(line)")
                        .font(.burin(BurinFontSize.caption))
                }
            }

            let deltaLines = report.capabilityDelta.summaryLines
            if !report.widensParentCeiling, !deltaLines.isEmpty {
                Text("Capability delta")
                    .font(.burin(BurinFontSize.caption, weight: .semibold))
                ForEach(deltaLines, id: \.self) { line in
                    Text("- \(line)")
                        .font(.burin(BurinFontSize.caption))
                }
            }

            let bundleDiagnostics = report.bundleValidation.errors + report.bundleValidation.warnings
            if !bundleDiagnostics.isEmpty {
                Text("Bundle diagnostics")
                    .font(.burin(BurinFontSize.caption, weight: .semibold))
                ForEach(report.bundleValidation.errors) { diagnostic in
                    Text("- error \(diagnostic.renderedLocation): \(diagnostic.message)")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.red)
                }
                ForEach(report.bundleValidation.warnings) { diagnostic in
                    Text("- warning \(diagnostic.renderedLocation): \(diagnostic.message)")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.orange)
                }
            }
        }
    }

    private func statusPill(valid: Bool, widening: Bool) -> some View {
        let label: String
        let color: Color
        if widening {
            label = "WIDENS"
            color = .red
        } else if valid {
            label = "valid"
            color = .green
        } else {
            label = "invalid"
            color = .orange
        }
        return Text(label)
            .font(.burin(BurinFontSize.micro, weight: .semibold))
            .foregroundColor(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15))
            .clipShape(Capsule())
    }
}
