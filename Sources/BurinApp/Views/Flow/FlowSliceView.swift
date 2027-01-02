//
//  FlowSliceView.swift
//  burin
//
//  Phase 0 slice review surface. Renders Ship-Captain-proposed slices as a
//  PR-like timeline with inline diffs, invariant verdicts, required-test
//  status, approval chain, and receipts. Reviewer can Accept,
//  Request-Changes, or Defer; decisions route through `FlowSliceService` →
//  `HarnFlowSliceHub` → bridge → Ship Captain's approval chain.
//

import SwiftUI
import AppKit
import CollaborationEngine

struct FlowSliceView: View {
    @ObservedObject var service: FlowSliceService

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if service.proposals.isEmpty {
                emptyState
            } else {
                content
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(BurinColors.surfaceChrome)
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: BurinSpacing.sm) {
            Text(ProjectSidebarTab.slices.title)
                .font(.burin(BurinFontSize.headline, weight: .semibold))
            Spacer()
            if !service.pendingProposals.isEmpty {
                Text("\(service.pendingProposals.count)")
                    .font(.burin(BurinFontSize.caption, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, BurinSpacing.xsm)
                    .padding(.vertical, 2)
                    .background(BurinColors.accent)
                    .continuousCornerRadius(BurinCornerRadius.md)
            }
        }
        .padding(.horizontal, BurinSpacing.md)
        .padding(.vertical, BurinSpacing.sm)
    }

    // MARK: - Empty state

    private var emptyState: some View {
        VStack(spacing: BurinSpacing.sm) {
            Image(systemName: "ferry")
                .font(.system(size: 28))
                .foregroundColor(.secondary.opacity(0.5))
            Text(L10n.FlowSliceReview.emptyTitle)
                .font(.burin(BurinFontSize.body, weight: .semibold))
            Text(L10n.FlowSliceReview.emptyMessage)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(BurinSpacing.lg)
    }

    // MARK: - Content

    private var content: some View {
        SidebarListDetail(page: "changes") {
            FlowSliceListView(service: service)
        } detail: {
            if let proposal = service.selectedProposal {
                FlowSliceDetailView(proposal: proposal, service: service)
            } else {
                Text(L10n.FlowSliceReview.errorNoSliceSelected)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

// MARK: - List

struct FlowSliceListView: View {
    @ObservedObject var service: FlowSliceService

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L10n.FlowSliceReview.listHeader.uppercased())
                    .font(.burin(BurinFontSize.caption, weight: .semibold))
                    .foregroundColor(.secondary)
                Spacer()
            }
            .padding(.horizontal, BurinSpacing.md)
            .padding(.top, BurinSpacing.sm)
            .padding(.bottom, BurinSpacing.xs)

            ScrollView {
                LazyVStack(spacing: BurinSpacing.xs) {
                    ForEach(service.proposals) { proposal in
                        FlowSliceListRow(
                            proposal: proposal,
                            isSelected: proposal.id == service.selectedSliceID,
                            onSelect: { service.selectedSliceID = proposal.id }
                        )
                    }
                }
                .padding(.horizontal, BurinSpacing.sm)
                .padding(.bottom, BurinSpacing.sm)
            }
        }
        .background(BurinColors.surfaceChrome)
    }
}

struct FlowSliceListRow: View {
    let proposal: FlowSliceProposal
    let isSelected: Bool
    let onSelect: () -> Void

    /// What the proposal holds, in words, without the kinds it has none of.
    private var contents: String {
        [
            (proposal.atoms.count, L10n.FlowSliceReview.atomCountSummary),
            (proposal.conflicts.count, L10n.FlowSliceReview.conflictCountSummary),
            (proposal.invariants.count, L10n.FlowSliceReview.invariantCountSummary),
            (proposal.requiredTests.count, L10n.FlowSliceReview.testCountSummary)
        ].filter { $0.0 > 0 }.map { $0.1($0.0) }.joined(separator: ", ")
    }

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: BurinSpacing.xxs) {
                HStack(spacing: BurinSpacing.xs) {
                    Image(systemName: proposal.state.iconName)
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(proposal.state.tintColor)
                    Text(proposal.title)
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                        .lineLimit(1)
                    Spacer()
                }
                HStack(spacing: BurinSpacing.xs) {
                    FlowSliceStatePill(state: proposal.state)
                    Spacer()
                }
                if !contents.isEmpty {
                    Text(contents)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(proposal.captain.persona)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            .padding(BurinSpacing.xsm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                    .fill(isSelected ? BurinColors.accentSubtle : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                    .stroke(BurinColors.borderSubtle.opacity(isSelected ? 0.7 : 0.0), lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - State helpers

struct FlowSliceStatePill: View {
    let state: FlowSliceState

    var body: some View {
        Text(state.displayLabel)
            .font(.burin(BurinFontSize.micro, weight: .bold))
            .foregroundColor(.white)
            .padding(.horizontal, BurinSpacing.xsm)
            .padding(.vertical, 2)
            .background(state.tintColor)
            .continuousCornerRadius(BurinCornerRadius.xs)
    }
}

extension FlowSliceState {
    var displayLabel: String {
        switch self {
        case .proposed: return L10n.FlowSliceReview.stateProposed
        case .underReview: return L10n.FlowSliceReview.stateUnderReview
        case .approved: return L10n.FlowSliceReview.stateApproved
        case .changesRequested: return L10n.FlowSliceReview.stateChangesRequested
        case .deferred: return L10n.FlowSliceReview.stateDeferred
        case .withdrawn: return L10n.FlowSliceReview.stateWithdrawn
        case .merged: return L10n.FlowSliceReview.stateMerged
        case .blocked: return L10n.FlowSliceReview.stateBlocked
        }
    }

    var iconName: String {
        switch self {
        case .proposed: return "circle"
        case .underReview: return "eye"
        case .approved: return "checkmark.seal.fill"
        case .changesRequested: return "arrow.uturn.left"
        case .deferred: return "pause.circle"
        case .withdrawn: return "xmark.circle"
        case .merged: return "tray.full"
        case .blocked: return "exclamationmark.octagon.fill"
        }
    }

    var tintColor: Color {
        switch self {
        case .proposed, .underReview: return BurinColors.accent
        case .approved, .merged: return Color.green
        case .changesRequested: return Color.orange
        case .deferred: return Color.gray
        case .withdrawn: return Color.secondary
        case .blocked: return Color.red
        }
    }
}
