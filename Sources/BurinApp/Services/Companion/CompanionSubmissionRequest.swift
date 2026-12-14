import Foundation
import BurinCompanionKit
import BurinCore
import CryptoKit

/// Validates one immutable device packet and owns its admission to the native
/// task. Harn's authored-message journal decides whether it was already saved.
struct CompanionSubmissionRequest: Sendable {
    enum Admission: Equatable {
        case saved(CompanionTarget)
        case started
        case refused(String)
    }
    @MainActor
    final class PendingAdmission {
        let identity: HarnValue
        var isWithdrawn = false
        init(identity: HarnValue) { self.identity = identity }
    }
    let submission: Submission
    let target: CompanionTarget
    let messageID: UUID
    let identity: HarnValue

    enum Failure: Error, LocalizedError {
        case invalid, conflict, foreignTask
        var errorDescription: String? {
            switch self {
            case .invalid: String(localized: "This drawing has an invalid request identity.")
            case .conflict: String(localized: "This request identity has conflicting saved input. No new turn was started.")
            case .foreignTask: String(localized: "This request belongs to a different saved task. No new turn was started.")
            }
        }
    }

    init(_ submission: Submission) throws {
        guard let target = submission.target, let messageID = UUID(uuidString: submission.id),
              submission.projectID == nil || submission.projectID == target.projectID else { throw Failure.invalid }
        self.submission = submission
        self.target = target
        self.messageID = messageID
        let digest = try Self.fingerprint(submission)
        identity = .dict([
            "type": .string("resource"),
            "resource": .dict([
                "uri": .string("burin-request://\(submission.id)"),
                "mimeType": .string("text/plain"),
                "text": .string(digest)
            ])
        ])
    }

    static func fingerprint(_ submission: Submission) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: try encoder.encode(submission)).map { String(format: "%02x", $0) }.joined()
    }

    func savedTarget() async throws -> CompanionTarget? {
        let store = HarnCanonicalSessionStore(projectRoot: URL(fileURLWithPath: target.projectID))
        let messages = try await Task.detached { try store.userMessages(callerID: submission.id, resourceURI: "burin-request://\(submission.id)") }.value
        guard !messages.isEmpty else { return nil }
        guard messages.count == 1, messages[0].content.blocks.contains(identity.toACPValue()) else { throw Failure.conflict }
        if case .session(let id) = target.conversation, id != messages[0].sessionID { throw Failure.foreignTask }
        return CompanionTarget(projectID: target.projectID, conversation: .session(messages[0].sessionID))
    }

    /// Fence the request synchronously, then reconcile its canonical receipt.
    @MainActor
    func withdraw(in workspaces: CompanionWorkspaces) -> Task<WithdrawalReceipt, Never> {
        let initialOwner = workspaces.conversation(for: target)
        let reservation = initialOwner?.pendingCompanionAdmissions[messageID]
        if let reservation, reservation.identity != identity {
            return Task { .init(submissionID: submission.id, status: .unresolved, detail: Failure.conflict.localizedDescription) }
        }
        let pending = reservation != nil
        reservation?.isWithdrawn = true
        let authored = initialOwner?.entries.contains { entry in
            (entry.id == messageID || entry.callerMessageId == submission.id)
                && entry.userTurnContent?.blocks.contains(identity.toACPValue()) == true
        } == true
        let stopped = (pending || authored) && initialOwner?.activeExecutionRequestIDs.contains(messageID) == true
            && (initialOwner?.isProcessing == true || initialOwner?.admittingTurn == true)
        if stopped, let initialOwner {
            initialOwner.cancelCurrentOperation()
        }
        return Task {
            func receipt(_ status: WithdrawalReceipt.Status, target: CompanionTarget? = nil, detail: String? = nil) -> WithdrawalReceipt {
                .init(submissionID: submission.id, status: status, target: target, detail: detail)
            }
            do {
                guard let acceptedTarget = try await savedTarget() else {
                    guard let initialOwner, workspaces.conversation(for: target) === initialOwner else {
                        return receipt(.unresolved, detail: "The draft is unavailable; cancellation remains saved on your iPad.")
                    }
                    guard initialOwner.activeVMBridge == nil, !initialOwner.admittingTurn else {
                        return receipt(.unresolved, detail: "The Mac is still reconciling this request. Cancellation is not confirmed.")
                    }
                    return receipt(.notAdmitted, target: target)
                }
                let owner = workspaces.conversation(for: acceptedTarget) ?? initialOwner.flatMap { candidate in
                    guard workspaces.conversation(for: target) === candidate,
                          candidate.activeExecutionRequestIDs.contains(messageID) else { return nil }
                    if case .session(let sessionID) = acceptedTarget.conversation { candidate.representedSessionID = sessionID }
                    return candidate
                }
                guard let owner else {
                    return receipt(.unresolved, target: acceptedTarget, detail: "Saved input was found, but its task is not open to receive Stop.")
                }
                if stopped { return receipt(.stopRequested, target: acceptedTarget) }
                guard owner.activeExecutionRequestIDs.contains(messageID), owner.isProcessing || owner.admittingTurn else {
                    return receipt(.superseded, target: acceptedTarget)
                }
                owner.cancelCurrentOperation()
                return receipt(.stopRequested, target: acceptedTarget)
            } catch {
                return receipt(.unresolved, detail: "Saved input could not be checked. Cancellation remains saved on your iPad.")
            }
        }
    }

    @MainActor
    private func reserveAdmission(in owner: ConversationManager?, reservation: PendingAdmission) -> Bool {
        if let owner, owner.representsCompanionTarget(target) {
            guard owner.pendingCompanionAdmissions[messageID] == nil else { return false }
            owner.pendingCompanionAdmissions[messageID] = reservation
        }
        return true
    }

    @MainActor
    private func clearPendingAdmission(from owner: ConversationManager?, reservation: PendingAdmission) {
        if owner?.pendingCompanionAdmissions[messageID] === reservation {
            owner?.pendingCompanionAdmissions.removeValue(forKey: messageID)
        }
    }

    /// The admission seam shared by the encrypted adapter and native product
    /// qualification. Reconcile the journal before dispatch, fence the owner
    /// across that read, and acknowledge only the runtime's authored event.
    @MainActor
    func admit(
        to owner: ConversationManager?,
        ownerIsCurrent: @escaping @MainActor () -> Bool,
        onCanonicalAcceptance: @escaping (Bool) -> Void
    ) -> Task<Admission, Never> {
        let generation = owner?.executionGeneration
        let reservation = PendingAdmission(identity: identity)
        guard reserveAdmission(in: owner, reservation: reservation) else {
            return Task { .refused("The Mac is already reconciling this request. It has not started another turn.") }
        }
        return Task {
            await reconcileAdmission(to: owner, generation: generation, reservation: reservation, ownerIsCurrent: ownerIsCurrent, onCanonicalAcceptance: onCanonicalAcceptance)
        }
    }

    @MainActor
    private func reconcileAdmission(
        to owner: ConversationManager?,
        generation: UUID?,
        reservation: PendingAdmission,
        ownerIsCurrent: @MainActor () -> Bool,
        onCanonicalAcceptance: @escaping (Bool) -> Void
    ) async -> Admission {
        var started = false
        defer {
            if !started { clearPendingAdmission(from: owner, reservation: reservation) }
        }
        do {
            if !HarnCanonicalSessionStore(projectRoot: URL(fileURLWithPath: target.projectID)).exists {
                let reader = try await CompanionWorkspaces.canonicalClient(projectRoot: target.projectID)
                _ = try await reader.listSessions(limit: 1)
            }
            if let saved = try await savedTarget() { return .saved(saved) }
        } catch {
            return .refused("Saved input could not be checked. Your request remains queued: \(error.localizedDescription)")
        }
        guard let owner, ownerIsCurrent(), owner.representsCompanionTarget(target), owner.executionGeneration == generation,
              owner.pendingCompanionAdmissions[messageID] === reservation else {
            return .refused("This request's task is no longer open. Select its task before sending.")
        }
        guard !reservation.isWithdrawn else { return .refused("This request was withdrawn before it started.") }
        guard submission.workIntent?.mode != .explore else {
            return .refused("Exploring ink does not start work. Use Start task when the request is ready.")
        }
        if let existing = owner.entries.first(where: { $0.id == messageID || $0.callerMessageId == submission.id }) {
            guard existing.userTurnContent?.blocks.contains(identity.toACPValue()) == true else {
                return .refused("The same request identity was used for different drawing bytes. Send the new revision with a new identity.")
            }
            guard existing.historyAnchor != nil else {
                return .refused("The Mac is still reconciling this request. It has not started another turn.")
            }
            return .saved(owner.companionTarget)
        }
        let blocks = submission.attachments.map { CompanionBridge.contentBlock(for: $0, submissionID: submission.id) } + [identity]
        let accepted: (Bool) -> Void = { accepted in
            clearPendingAdmission(from: owner, reservation: reservation)
            onCanonicalAcceptance(accepted)
        }
        if submission.workIntent?.mode.changesActiveTurn == true, owner.canSteerActiveRun {
            guard owner.pendingCanonicalAcceptance == nil else {
                return .refused("The previous correction is still being confirmed.")
            }
            let objective = submission.workIntent?.mode == .retarget ? submission.note?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            if submission.workIntent?.mode == .retarget, objective?.isEmpty != false {
                return .refused("Write or dictate the replacement objective before replacing this task's goal.")
            }
            owner.pendingCanonicalAcceptance = (messageID, accepted)
            let images = submission.images.map { HarnValue.dict(["type": .string("image"), "base64": .string($0.base64EncodedString()), "media_type": .string("image/png")]) }
            owner.sendMidTurnSteering(submission.summary, entryID: messageID, content: UserTurnContent(prompt: submission.summary, attachments: images + blocks), objective: objective)
            started = true
            return .started
        }
        guard submission.workIntent?.mode != .retarget else {
            return .refused("This task is not accepting goal replacements. Resume it or start a new task; the replacement has not been applied.")
        }
        guard owner.startTurn(submission.summary, images: submission.images, contentBlocks: blocks, messageID: messageID, onCanonicalAcceptance: accepted) else {
            return .refused("Burin Code can't start a turn right now. Your request remains queued until its task can continue.")
        }
        started = true
        return .started
    }
}
