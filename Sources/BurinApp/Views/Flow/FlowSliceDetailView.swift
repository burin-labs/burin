//
//  FlowSliceDetailView.swift
//  burin
//
//  Detail pane of the slice review surface: header, timeline, invariants,
//  required tests, approval chain, receipts, and decision footer.
//

import SwiftUI
import AppKit
import CollaborationEngine

struct FlowSliceDetailView: View {
    let proposal: FlowSliceProposal
    @ObservedObject var service: FlowSliceService

    @State private var hoveredAtomId: String?

    private var canAccept: Bool {
        proposal.conflicts.isEmpty
            && !proposal.invariants.contains(where: { $0.verdict == .block })
            && proposal.requiredTests.allSatisfy { $0.status != .failed && $0.status != .error }
            && service.pendingDecisionSliceID != proposal.id
    }

    var body: some View {
        VStack(spacing: 0) {
            sliceHeader
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: BurinSpacing.lg) {
                    if let summary = proposal.summary, !summary.isEmpty {
                        Text(summary)
                            .font(.burin(BurinFontSize.body))
                            .foregroundColor(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    conflictsSection
                    timelineSection
                    invariantsSection
                    requiredTestsSection
                    approvalsSection
                    receiptsSection
                }
                .padding(BurinSpacing.md)
            }
            Divider()
            FlowSliceActionsFooter(
                proposal: proposal,
                service: service,
                canAccept: canAccept
            )
        }
    }

    // MARK: - Header

    private var sliceHeader: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.xs) {
            HStack(spacing: BurinSpacing.xsm) {
                Image(systemName: proposal.state.iconName)
                    .font(.burin(BurinFontSize.headline))
                    .foregroundColor(proposal.state.tintColor)
                Text(proposal.title)
                    .font(.burin(BurinFontSize.headline, weight: .semibold))
                    .lineLimit(2)
                FlowSliceStatePill(state: proposal.state)
                Spacer()
            }
            HStack(spacing: BurinSpacing.md) {
                metaField(label: L10n.FlowSliceReview.captainLabel, value: proposal.captain.persona)
                if let intentId = proposal.intentId {
                    metaField(label: L10n.FlowSliceReview.intentLabel, value: intentId)
                }
                metaField(label: L10n.FlowSliceReview.createdLabel, value: relativeDateLabel(proposal.createdAt))
                metaField(label: L10n.FlowSliceReview.updatedLabel, value: relativeDateLabel(proposal.updatedAt))
                Spacer()
            }
        }
        .padding(BurinSpacing.md)
    }

    @ViewBuilder
    private func metaField(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label.uppercased())
                .font(.burin(BurinFontSize.caption, weight: .semibold))
                .foregroundColor(.secondary)
            Text(value)
                .font(.burin(BurinFontSize.caption, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    // MARK: - Timeline

    private var conflictsSection: some View {
        sectionScaffold(title: L10n.FlowSliceReview.conflictsSection,
                        count: proposal.conflicts.count) {
            if proposal.conflicts.isEmpty {
                emptyText(L10n.FlowSliceReview.conflictCountSummary(0))
            } else {
                VStack(alignment: .leading, spacing: BurinSpacing.sm) {
                    ForEach(proposal.conflicts) { conflict in
                        FlowConflictView(
                            conflict: conflict,
                            isPending: service.isConflictResolutionPending(conflict),
                            onResolve: { kind in
                                service.submitConflictResolution(conflict, kind: kind)
                            }
                        )
                    }
                    InfoBanner(
                        symbol: "exclamationmark.triangle.fill",
                        tint: .orange,
                        message: L10n.FlowSliceReview.conflictsBlockAcceptHint
                    )
                }
            }
        }
    }

    private var timelineSection: some View {
        sectionScaffold(title: L10n.FlowSliceReview.timelineSection,
                        count: proposal.atoms.count) {
            if proposal.atoms.isEmpty {
                emptyText(L10n.FlowSliceReview.atomCountSummary(0))
            } else {
                VStack(alignment: .leading, spacing: BurinSpacing.sm) {
                    ForEach(proposal.atoms) { atom in
                        FlowSliceAtomCard(
                            atom: atom,
                            isHovered: hoveredAtomId == atom.atomId,
                            onHover: { hovered in
                                hoveredAtomId = hovered ? atom.atomId : nil
                            }
                        )
                    }
                }
            }
        }
    }

    // MARK: - Invariants

    private var invariantsSection: some View {
        sectionScaffold(title: L10n.FlowSliceReview.invariantsSection,
                        count: proposal.invariants.count) {
            if proposal.invariants.isEmpty {
                emptyText(L10n.FlowSliceReview.invariantCountSummary(0))
            } else {
                VStack(alignment: .leading, spacing: BurinSpacing.xsm) {
                    ForEach(proposal.invariants) { invariant in
                        FlowSliceInvariantRow(result: invariant)
                    }
                }
                if proposal.invariants.contains(where: { $0.verdict == .block }) {
                    InfoBanner(
                        symbol: "exclamationmark.octagon.fill",
                        tint: .red,
                        message: L10n.FlowSliceReview.blockedHint
                    )
                } else if proposal.invariants.contains(where: { $0.verdict == .requireApproval }) {
                    InfoBanner(
                        symbol: "person.badge.shield.checkmark",
                        tint: .orange,
                        message: L10n.FlowSliceReview.approvalGated
                    )
                }
            }
        }
    }

    // MARK: - Tests

    private var requiredTestsSection: some View {
        sectionScaffold(title: L10n.FlowSliceReview.testsSection,
                        count: proposal.requiredTests.count) {
            if proposal.requiredTests.isEmpty {
                emptyText(L10n.FlowSliceReview.testCountSummary(0))
            } else {
                VStack(alignment: .leading, spacing: BurinSpacing.xs) {
                    ForEach(proposal.requiredTests) { test in
                        FlowSliceTestRow(test: test)
                    }
                }
            }
        }
    }

    // MARK: - Approvals

    private var approvalsSection: some View {
        sectionScaffold(title: L10n.FlowSliceReview.approvalsSection,
                        count: proposal.approvalChain.count) {
            if proposal.approvalChain.isEmpty {
                emptyText("—")
            } else {
                VStack(alignment: .leading, spacing: BurinSpacing.xsm) {
                    ForEach(proposal.approvalChain) { entry in
                        FlowSliceApprovalRow(entry: entry)
                    }
                }
            }
        }
    }

    // MARK: - Receipts

    private var receiptsSection: some View {
        sectionScaffold(title: L10n.FlowSliceReview.receiptsSection,
                        count: proposal.receipts.count) {
            if proposal.receipts.isEmpty {
                emptyText("—")
            } else {
                VStack(alignment: .leading, spacing: BurinSpacing.xs) {
                    ForEach(proposal.receipts) { receipt in
                        FlowSliceReceiptRow(receipt: receipt)
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    @ViewBuilder
    private func sectionScaffold<Content: View>(
        title: String,
        count: Int,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: BurinSpacing.xsm) {
            HStack(spacing: BurinSpacing.xs) {
                Text(title.uppercased())
                    .font(.burin(BurinFontSize.caption, weight: .semibold))
                    .foregroundColor(.secondary)
                if count > 0 {
                    Text("\(count)")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, BurinSpacing.xs)
                        .padding(.vertical, 1)
                        .background(BurinColors.surfaceSubtle)
                        .continuousCornerRadius(BurinCornerRadius.xs)
                }
                Spacer()
            }
            content()
        }
    }

    @ViewBuilder
    private func emptyText(_ message: String) -> some View {
        Text(message)
            .font(.burin(BurinFontSize.caption))
            .foregroundColor(.secondary)
    }

    private func relativeDateLabel(_ iso: String) -> String {
        guard let date = SharedISO8601.date(from: iso) else {
            return iso
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - Info banner

private struct InfoBanner: View {
    let symbol: String
    let tint: Color
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: BurinSpacing.xsm) {
            Image(systemName: symbol)
                .foregroundColor(tint)
            Text(message)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.primary)
            Spacer()
        }
        .padding(BurinSpacing.xsm)
        .background(tint.opacity(0.1))
        .continuousCornerRadius(BurinCornerRadius.md)
    }
}
