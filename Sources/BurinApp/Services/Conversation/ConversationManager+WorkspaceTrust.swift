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

struct ReplyTrust {
    let generation: UUID
    let folder: String
    let isTrusted: Bool
    let level: WorkspaceTrustLevel
    /// Also true once the folder gains trust while the reply runs. The reply
    /// keeps its limits then, but there is trust to lose.
    var wasTrusted: Bool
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
        if mode.approvalResolver == .autoReview, !request.reviewerAnswered, !request.needsThePerson {
            return AgentToolApprovalDecision(approved: false, reason: Self.trustedNowRetry)
        }
        return await approvalQueue.request(request.withoutWorkspaceTrustAsk())
    }

    /// A reply that started with full access does not carry on without it. The
    /// next message starts a runtime with the limits the folder has by then.
    /// Its commands end at once; the reply itself gets its usual time to finish.
    @discardableResult
    func stopIfTrustWasTakenAway() -> Bool {
        let isTrusted = replyTrust.map { WorkspaceTrustStore.shared.allowsProjectPrograms(in: $0.folder) }
        if isTrusted == true { replyTrust?.wasTrusted = true }
        let isLost = replyTrust?.wasTrusted == true && isTrusted == false
        let stops = (isProcessing || admittingTurn) && (isLost || activeVMBridge?.outlivesFolderTrust == true)
        if stops {
            let usedTools = entries.reversed().prefix { $0.kind != .userMessage }.contains { $0.kind == .toolCall }
            stopReply(notice: usedTools ? "\(Self.stoppedWithoutTrust) \(Self.serverMayStillRun)" : Self.stoppedWithoutTrust)
        }
        workspaceRuntime.retireIfTrustWasTakenAway()
        return stops
    }

    @discardableResult
    func stopIfPrivacyTightened(to profile: PrivacyProfile?) -> Bool {
        guard let bridge = activeVMBridge, bridge.privacyTightened(to: profile) else { return false }
        return stopForPrivacyChange()
    }

    @discardableResult
    func stopForPrivacyChange() -> Bool {
        guard isProcessing || admittingTurn else { return false }
        let notice = activeVMBridge?.isBetweenReplies == true
            ? nil : String(localized: "Burin stopped this reply because your privacy settings changed.")
        stopReply(notice: notice)
        return true
    }

    private func stopReply(notice: String?) {
        let bridge = activeVMBridge
        cancelCurrentOperation()
        bridge?.endPrograms()
        workspaceRuntime.retire()
        if let notice { appendConversationSystemEntry(notice) }
    }

    func appendConversationSystemEntry(_ text: String, level: TranscriptNoticeLevel = .info) {
        let entry = ChatEntry.turnOutcomeNotice(text, level: level)
        tree.append(entry: entry, parentId: nil)
        appendConversationLogEntry(entry)
    }

    /// Read once when a reply starts. The watcher sees a change from then on,
    /// and the reply looks once more when it runs.
    func trustForReply() -> ReplyTrust {
        let folder = pendingPersonaInvocation?.scopeRoot ?? projectRoot
        if let replyTrust, replyTrust.generation == executionGeneration, replyTrust.folder == folder { return replyTrust }
        let isTrusted = WorkspaceTrustStore.shared.allowsProjectPrograms(in: folder)
        let trust = ReplyTrust(
            generation: executionGeneration, folder: folder, isTrusted: isTrusted,
            level: workspaceTrustResolver(projectRoot), wasTrusted: isTrusted
        )
        replyTrust = trust
        return trust
    }

    func forgetTrust(of generation: UUID) {
        if replyTrust?.generation == generation { replyTrust = nil }
    }

    private static func sameFolder(_ lhs: String, _ rhs: String) -> Bool {
        WorkspaceTrustStore.normalizedProjectRoot(lhs) == WorkspaceTrustStore.normalizedProjectRoot(rhs)
    }

    static let stoppedWithoutTrust = String(localized: "Burin stopped this reply because the folder is no longer trusted.")
    /// A program that cut itself off from the reply is not found.
    static let serverMayStillRun = String(localized: "A server it started in the background may still be running.")
    static let trustedNowRetry = String(localized: "This folder is trusted now. Make the same call again.")
}
