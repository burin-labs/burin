//
//  ConversationManager+WorkspaceTrust.swift
//  BurinApp
//
//  The mid-turn trust question. An Agent turn in a folder the person has not
//  trusted reaches its first edit or command; instead of a refusal, the
//  approval card asks once whether to trust the folder, and trusting it
//  carries on the same turn.
//

import Foundation
import BurinCore

extension Notification.Name {
    /// Posted with the folder path as `object` once a turn's trust card is
    /// answered Trust, so the window's trust state follows the store.
    static let workspaceTrustGranted = Notification.Name("burin.workspaceTrustGranted")
}

extension ConversationManager {
    /// Answer a call Harn held only on folder trust. The first such call asks
    /// the folder question. After Trust, every held call takes the path a
    /// trusted folder gives it: the policy's own allow or refusal, the Auto
    /// review model, or a person. Trust never answers a call by itself.
    func answerWorkspaceTrustAsk(_ request: PermissionApprovalRequest) async -> AgentToolApprovalDecision {
        let refusal = AgentToolApprovalDecision(approved: false, reason: PermissionPolicyStore.untrustedFolderRefusal)
        let root = projectRoot
        guard !root.isEmpty else { return refusal }
        if workspaceTrustResolver(root) != .trusted {
            guard await approvalQueue.request(request).approved else { return refusal }
            // The card was about `root`. If the workspace moved while it was
            // open, the answer is about a folder the call no longer runs in.
            guard Self.sameFolder(projectRoot, root) else { return refusal }
            WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root)
            let trustedStore = PermissionPolicyStore(projectRoot: root, workspaceTrust: .trusted)
            await approvalQueue.setPolicyStore(trustedStore)
            NotificationCenter.default.post(name: .workspaceTrustGranted, object: root)
        }
        let store = PermissionPolicyStore(projectRoot: root, workspaceTrust: .trusted)
        let mode = ApprovalMode.current
        if let decided = store.decisionOnceTrusted(for: request, mode: mode.permissionApprovalMode) {
            return decided
        }
        // Harn fixed this turn's policy before the folder was trusted, so the
        // review model declined to judge this call. The retry is reviewed: the
        // pipeline reads the live trust between model turns and from then on
        // hands held calls to the reviewer.
        if mode.approvalResolver == .autoReview, !request.reviewerAnswered {
            return AgentToolApprovalDecision(approved: false, reason: Self.trustedNowRetry)
        }
        return await approvalQueue.request(request.withoutWorkspaceTrustAsk())
    }

    /// A reply that started with full access does not carry on without it. The
    /// next message starts a runtime with the limits the folder has by then.
    func stopIfTrustWasTakenAway() {
        if isProcessing || admittingTurn, activeVMBridge?.outlivesFolderTrust == true {
            cancelCurrentOperation()
            appendConversationSystemEntry(Self.stoppedWithoutTrust)
        }
        if !WorkspaceTrustStore.shared.allowsProjectPrograms(in: projectRoot) { workspaceRuntime.retire() }
    }

    private static func sameFolder(_ lhs: String, _ rhs: String) -> Bool {
        WorkspaceTrustStore.normalizedProjectRoot(lhs) == WorkspaceTrustStore.normalizedProjectRoot(rhs)
    }

    static let stoppedWithoutTrust = String(localized: "Burin stopped this reply because the folder is no longer trusted.")
    static let trustedNowRetry = String(localized: "This folder is trusted now. Make the same call again.")
}
