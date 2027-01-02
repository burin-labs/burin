//
//  FlowSliceService.swift
//  burin
//
//  ObservableObject for the slice review surface. Subscribes to
//  HarnFlowSliceHub for proposals/updates/withdrawals from the Ship Captain
//  and forwards reviewer decisions back through the hub's decision sink.
//

import Foundation
import Combine
import SwiftUI
import BurinCore
import CollaborationEngine

@MainActor
final class FlowSliceService: ObservableObject {

    @Published private(set) var proposals: [FlowSliceProposal] = []
    @Published var selectedSliceID: String?
    @Published var requestChangesDraft: String = ""
    @Published private(set) var pendingDecisionSliceID: String?
    @Published private(set) var pendingConflictDecisionIDs: Set<String> = []
    @Published private(set) var lastError: String?
    @Published var projectRoot: String?

    private var registrationID: UUID?
    private let hub: HarnFlowSliceHub

    var selectedProposal: FlowSliceProposal? {
        guard let selectedSliceID else { return nil }
        return proposals.first(where: { $0.id == selectedSliceID })
    }

    /// Proposals that wait for this person. One sent back for changes waits for
    /// its author, and a deferred one was put aside on purpose.
    var pendingProposals: [FlowSliceProposal] {
        proposals.filter { $0.state.awaitsDecision }
    }

    init(hub: HarnFlowSliceHub = .shared, projectRoot: String? = nil) {
        self.hub = hub
        self.projectRoot = projectRoot
    }

    deinit {
        if let registrationID {
            hub.unregister(registrationID)
        }
    }

    // MARK: - Lifecycle

    func configure(projectRoot: String?) {
        let normalized = projectRoot?.standardizingPath
        guard normalized != self.projectRoot || registrationID == nil else { return }
        self.projectRoot = normalized
        self.proposals = []
        self.selectedSliceID = nil
        self.pendingDecisionSliceID = nil
        self.pendingConflictDecisionIDs = []
        if let registrationID {
            hub.unregister(registrationID)
        }
        registrationID = hub.register(projectRoot: normalized) { [weak self] event in
            Task { @MainActor in
                self?.apply(event: event)
            }
        }
    }

    func clear() {
        if let registrationID {
            hub.unregister(registrationID)
            self.registrationID = nil
        }
        proposals = []
        selectedSliceID = nil
        pendingDecisionSliceID = nil
        pendingConflictDecisionIDs = []
        lastError = nil
    }

    // MARK: - Decisions

    func submitAccept() {
        submitDecision(kind: .accept, comment: nil)
    }

    func submitDeferReview() {
        submitDecision(kind: .deferReview, comment: nil)
    }

    func submitRequestChanges() {
        let trimmed = requestChangesDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            lastError = L10n.FlowSliceReview.errorRequestChangesEmpty
            return
        }
        submitDecision(kind: .requestChanges, comment: trimmed)
        requestChangesDraft = ""
    }

    func submitDismiss() {
        submitDecision(kind: .dismiss, comment: nil)
    }

    func isConflictResolutionPending(_ conflict: FlowConflict) -> Bool {
        pendingConflictDecisionIDs.contains(conflict.id)
    }

    func submitConflictResolution(
        _ conflict: FlowConflict,
        kind: FlowConflictResolutionKind,
        comment: String? = nil
    ) {
        guard let slice = selectedProposal else {
            lastError = L10n.FlowSliceReview.errorNoSliceSelected
            return
        }
        let decision = FlowConflictDecision(
            sliceId: slice.id,
            conflictId: conflict.id,
            kind: kind,
            comment: comment,
            principal: localPrincipalIdentity(),
            persona: "burin-code",
            timestamp: FlowProvenance.nowTimestamp()
        )
        pendingConflictDecisionIDs.insert(conflict.id)
        hub.submitConflictDecision(decision, projectRoot: projectRoot)
        lastError = nil
        applyOptimisticConflictDecision(decision)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self?.pendingConflictDecisionIDs.remove(conflict.id)
        }
    }

    private func submitDecision(kind: FlowSliceDecisionKind, comment: String?) {
        guard let slice = selectedProposal else {
            lastError = L10n.FlowSliceReview.errorNoSliceSelected
            return
        }
        let decision = FlowSliceDecision(
            sliceId: slice.id,
            kind: kind,
            comment: comment,
            principal: localPrincipalIdentity(),
            persona: "burin-code",
            timestamp: FlowProvenance.nowTimestamp()
        )
        pendingDecisionSliceID = slice.id
        hub.submitDecision(decision, projectRoot: projectRoot)
        lastError = nil
        applyOptimisticDecision(decision)
        // Decision sink is fire-and-forget — pendingDecisionSliceID is cleared
        // when a `flow/slice_updated` lands (or after a short timeout).
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if self?.pendingDecisionSliceID == slice.id {
                self?.pendingDecisionSliceID = nil
            }
        }
    }

    private func applyOptimisticDecision(_ decision: FlowSliceDecision) {
        guard let index = proposals.firstIndex(where: { $0.id == decision.sliceId }) else { return }
        let existing = proposals[index]
        let entry = FlowApprovalEntry(
            id: "local-\(decision.timestamp)",
            principal: decision.principal,
            persona: decision.persona,
            role: .human,
            decision: decision.approvalDecision,
            comment: decision.comment,
            timestamp: decision.timestamp
        )
        let updated = FlowSliceProposal(
            id: existing.id,
            intentId: existing.intentId,
            projectRoot: existing.projectRoot,
            title: existing.title,
            summary: existing.summary,
            state: decision.optimisticState(currentState: existing.state),
            captain: existing.captain,
            atoms: existing.atoms,
            conflicts: existing.conflicts,
            invariants: existing.invariants,
            requiredTests: existing.requiredTests,
            approvalChain: existing.approvalChain + [entry],
            receipts: existing.receipts,
            createdAt: existing.createdAt,
            updatedAt: decision.timestamp
        )
        proposals[index] = updated
    }

    private func applyOptimisticConflictDecision(_ decision: FlowConflictDecision) {
        guard let index = proposals.firstIndex(where: { $0.id == decision.sliceId }) else { return }
        let existing = proposals[index]
        let remainingConflicts = existing.conflicts.filter { $0.id != decision.conflictId }
        let receipt = FlowReceipt(
            id: "local-conflict-\(decision.timestamp)",
            kind: "flow_conflict_resolution",
            label: decision.kind.rawValue.replacingOccurrences(of: "_", with: " "),
            status: .info,
            summary: decision.comment,
            detailURL: nil,
            timestamp: decision.timestamp
        )
        let updated = FlowSliceProposal(
            id: existing.id,
            intentId: existing.intentId,
            projectRoot: existing.projectRoot,
            title: existing.title,
            summary: existing.summary,
            state: existing.state,
            captain: existing.captain,
            atoms: existing.atoms,
            conflicts: remainingConflicts,
            invariants: existing.invariants,
            requiredTests: existing.requiredTests,
            approvalChain: existing.approvalChain,
            receipts: existing.receipts + [receipt],
            createdAt: existing.createdAt,
            updatedAt: decision.timestamp
        )
        proposals[index] = updated
    }

    // MARK: - Inbound events

    private func apply(event: HarnFlowSliceHub.Event) {
        switch event {
        case .proposed(let proposal):
            upsert(proposal)
            if selectedSliceID == nil {
                selectedSliceID = proposal.id
            }
        case .updated(let proposal):
            upsert(proposal)
            if pendingDecisionSliceID == proposal.id {
                pendingDecisionSliceID = nil
            }
            prunePendingConflictDecisions()
        case .withdrawn(let sliceId, _):
            proposals.removeAll(where: { $0.id == sliceId })
            if selectedSliceID == sliceId {
                selectedSliceID = (pendingProposals.first ?? proposals.first)?.id
            }
            if pendingDecisionSliceID == sliceId {
                pendingDecisionSliceID = nil
            }
            prunePendingConflictDecisions()
        }
    }

    private func upsert(_ proposal: FlowSliceProposal) {
        if let index = proposals.firstIndex(where: { $0.id == proposal.id }) {
            proposals[index] = proposal
        } else {
            proposals.append(proposal)
        }
        proposals.sort(by: { $0.updatedAt > $1.updatedAt })
    }

    private func prunePendingConflictDecisions() {
        let activeConflictIDs = Set(proposals.flatMap { proposal in
            proposal.conflicts.map(\.id)
        })
        pendingConflictDecisionIDs.formIntersection(activeConflictIDs)
    }

    // MARK: - Helpers

    private func localPrincipalIdentity() -> String {
        ProcessInfo.processInfo.userName
    }
}

private extension FlowSliceState {
    var awaitsDecision: Bool {
        switch self {
        case .proposed, .underReview:
            return true
        case .changesRequested, .deferred, .approved, .merged, .blocked, .withdrawn:
            return false
        }
    }
}

private extension String {
    var standardizingPath: String {
        (self as NSString).standardizingPath
    }
}

private extension FlowSliceDecision {
    var approvalDecision: FlowApprovalDecision {
        switch kind {
        case .accept: return .accepted
        case .requestChanges: return .changesRequested
        case .deferReview: return .deferred
        case .dismiss: return .dismissed
        }
    }

    func optimisticState(currentState: FlowSliceState) -> FlowSliceState {
        switch kind {
        case .accept: return .approved
        case .requestChanges: return .changesRequested
        case .deferReview: return .deferred
        case .dismiss: return .withdrawn
        }
    }
}
