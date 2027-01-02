//
//  NeedsInputNotifier.swift
//  BurinApp
//
//  Posts a "Waiting for your input" system notification when a conversation
//  starts waiting on the user — either a pending tool approval or an
//  `ask_user_question`. Observes the same MainActor state the in-app
//  ApprovalSheet / question input already drive, so it adds the desktop
//  notification without disturbing those surfaces.
//
//  De-duped so a single waiting state raises one notification, not one per
//  Combine republish. Gating (opt-in, needs-input event flag) lives in
//  `NotificationManager.notifyNeedsInput` / the shared config.
//

import Combine
import Foundation
import BurinCore

@MainActor
final class NeedsInputNotifier {
    private let approvalObserver: ApprovalQueueObserver
    private let questionState: ConversationQuestionState
    private let projectRoot: () -> String
    private let sessionRoute: () -> SessionTitleService.SessionRoute?

    private var cancellables: Set<AnyCancellable> = []
    /// Approval IDs we've already announced. Pruned to the still-pending set so
    /// a re-queued id can re-notify, but a republish of the same pending list
    /// stays silent.
    private var notifiedApprovalIDs: Set<String> = []
    private var lastNotifiedQuestion: String?

    init(
        approvalObserver: ApprovalQueueObserver,
        questionState: ConversationQuestionState,
        projectRoot: @escaping () -> String,
        sessionRoute: @escaping () -> SessionTitleService.SessionRoute?
    ) {
        self.approvalObserver = approvalObserver
        self.questionState = questionState
        self.projectRoot = projectRoot
        self.sessionRoute = sessionRoute
    }

    func install() {
        guard cancellables.isEmpty else { return }
        approvalObserver.$pending
            .sink { [weak self] pending in self?.handlePending(pending) }
            .store(in: &cancellables)
        questionState.$pending
            .sink { [weak self] pending in self?.handleQuestion(pending?.request.question) }
            .store(in: &cancellables)
    }

    private func handlePending(_ pending: [ApprovalQueue.PendingApproval]) {
        let currentIDs = Set(pending.map(\.id))
        // Drop announcements for requests that have been resolved so the same
        // id could legitimately re-notify if it ever re-enters the queue.
        notifiedApprovalIDs.formIntersection(currentIDs)

        let newlyPending = currentIDs.subtracting(notifiedApprovalIDs)
        guard !newlyPending.isEmpty else { return }
        notifiedApprovalIDs.formUnion(newlyPending)
        // Feed the human-readable request summary (the command / path / url or a
        // composed action description) as the summary context so the optional
        // headline can name what needs approving, not just "waiting".
        let detail = pending.first { newlyPending.contains($0.id) }?.request.displaySummary
        postNeedsInput(reason: "approval", detail: detail)
    }

    private func handleQuestion(_ question: String?) {
        guard let question, !question.isEmpty else {
            lastNotifiedQuestion = nil
            return
        }
        guard question != lastNotifiedQuestion else { return }
        lastNotifiedQuestion = question
        // The question text itself is the richest possible context — pass it so
        // the summary can render e.g. "<session> needs you to answer a question
        // about scope" instead of a generic waiting toast.
        postNeedsInput(reason: "question", detail: question)
    }

    private func postNeedsInput(reason: String, detail: String?) {
        let root = projectRoot()
        let label = root.isEmpty ? "Burin agent" : (root as NSString).lastPathComponent
        NotificationManager.shared.notifyNeedsInput(
            title: "Waiting for your input",
            body: label,
            detail: detail,
            sessionRoute: sessionRoute(),
            userInfo: [
                "workflow_notification_id": UUID().uuidString,
                "needs_input_reason": reason,
                "project_root": root
            ]
        )
    }
}
