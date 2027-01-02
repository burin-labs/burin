//
//  FlowSliceActionsFooter.swift
//  burin
//
//  Decision footer for the slice review surface. Phase 0 routes
//  Accept / Request-Changes / Defer / Dismiss back through the bridge to the
//  Ship Captain's approval chain.
//

import SwiftUI
import CollaborationEngine

struct FlowSliceActionsFooter: View {
    let proposal: FlowSliceProposal
    @ObservedObject var service: FlowSliceService
    /// Why Accept is off, or nil when nothing stands in its way.
    let acceptBlocker: String?

    @State private var showRequestChanges = false

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.xsm) {
            if let error = service.lastError, !error.isEmpty {
                Text(error)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.red)
            }
            if showRequestChanges {
                requestChangesEditor
            }
            if let acceptBlocker {
                Text(acceptBlocker)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            FlowLayout(spacing: BurinSpacing.xsm) {
                Button(action: {
                    if showRequestChanges {
                        service.submitRequestChanges()
                        if service.lastError == nil { showRequestChanges = false }
                    } else {
                        showRequestChanges = true
                    }
                }, label: {
                    Label(L10n.FlowSliceReview.requestChangesButton, systemImage: "arrow.uturn.left")
                })
                .buttonStyle(.burinStandard)
                .disabled(service.pendingDecisionSliceID == proposal.id)

                Button(action: { service.submitDeferReview() }, label: {
                    Label(L10n.FlowSliceReview.deferButton, systemImage: "pause.circle")
                })
                .buttonStyle(.burinStandard)
                .disabled(service.pendingDecisionSliceID == proposal.id)

                Button(role: .destructive, action: { service.submitDismiss() }, label: {
                    Label(L10n.FlowSliceReview.dismissButton, systemImage: "xmark.circle")
                })
                .buttonStyle(.burinDestructive)
                .disabled(service.pendingDecisionSliceID == proposal.id)

                Button(action: {
                    showRequestChanges = false
                    service.submitAccept()
                }, label: {
                    Label(
                        service.pendingDecisionSliceID == proposal.id
                            ? L10n.FlowSliceReview.acceptingButton
                            : L10n.FlowSliceReview.acceptButton,
                        systemImage: "checkmark.seal"
                    )
                })
                .buttonStyle(.burinPrimary)
                .keyboardShortcut(.defaultAction)
                .disabled(acceptBlocker != nil || service.pendingDecisionSliceID == proposal.id)
                .help(acceptBlocker ?? "")
                .accessibilityHint(acceptBlocker ?? "")
                .accessibilityIdentifier("flow.accept")
            }
        }
        .padding(BurinSpacing.md)
        .background(BurinColors.surfaceChrome)
    }

    @ViewBuilder
    private var requestChangesEditor: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.xs) {
            TextEditor(text: $service.requestChangesDraft)
                .font(.burin(BurinFontSize.body))
                .frame(minHeight: 60, maxHeight: 120)
                .padding(BurinSpacing.xsm)
                .background(BurinColors.sectionBackground)
                .continuousCornerRadius(BurinCornerRadius.md)
                .overlay(alignment: .topLeading) {
                    if service.requestChangesDraft.isEmpty {
                        Text(L10n.FlowSliceReview.requestChangesPlaceholder)
                            .font(.burin(BurinFontSize.body))
                            .foregroundColor(.secondary)
                            .padding(.horizontal, BurinSpacing.sm)
                            .padding(.vertical, BurinSpacing.xs + 2)
                            .allowsHitTesting(false)
                    }
                }
        }
    }
}
