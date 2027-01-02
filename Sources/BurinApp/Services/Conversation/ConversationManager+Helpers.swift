//
//  ConversationManager+Helpers.swift
//  burin
//
//  Utility methods: undo/redo, plan mode, git helpers, tool labels,
//  reflection, message management, and conversation persistence.
//

import Foundation
import BurinCore

extension ConversationManager {

    // MARK: - Undo / Redo

    /// Where the assistant may write, and so where its edits are taken back.
    var editableRoots: [String] { toolExecutor?.writableRoots ?? [projectRoot] }

    func fullPath(_ path: String, in root: String? = nil) -> String {
        path.hasPrefix("/") ? path : ((root ?? projectRoot) as NSString).appendingPathComponent(path)
    }

    func undoLastEdits() {
        tree.append(entry: ChatEntry(kind: .userMessage, text: "/undo", origin: .ideUser), parentId: nil)
        guard !lastEditBatch.isEmpty else {
            tree.append(entry: ChatEntry(kind: .assistantText, text: "Nothing to undo — no recent edits."), parentId: nil)
            return
        }
        let (done, left) = changeFiles(lastEditBatch, done: { "Reverted \($0.count) file(s): " }, with: { change, path, writer in
            guard change.hadText else { throw ReviewedFile.Refusal.notText(ReviewedFile.shown(path, by: writer)) }
            return try ReviewedFile.replace(
                change.after, with: change.before, at: path, hasOtherChanges: change.hasOtherChanges,
                permissions: change.permissions, by: writer
            )
        })
        lastEditBatch = left
        undoneEditBatch += done
    }

    func redoLastEdits() {
        tree.append(entry: ChatEntry(kind: .userMessage, text: "/redo", origin: .ideUser), parentId: nil)
        guard !undoneEditBatch.isEmpty else {
            tree.append(entry: ChatEntry(kind: .assistantText, text: "Nothing to redo."), parentId: nil)
            return
        }
        let (done, left) = changeFiles(undoneEditBatch, done: { _ in "Re-applied changes to: " }, with: { change, path, writer in
            try ReviewedFile.replace(change.before, with: change.after, at: path, by: writer)
        })
        undoneEditBatch = left
        lastEditBatch += done
    }

    /// Changes each file it may, and names the others with the reason.
    private func changeFiles(
        _ batch: [ChangedFile], done title: ([ChangedFile]) -> String,
        with change: (ChangedFile, String, ProjectFile.Writer) throws -> Bool
    ) -> (done: [ChangedFile], left: [ChangedFile]) {
        var (done, left, reasons): ([ChangedFile], [ChangedFile], [String]) = ([], [], [])
        for file in batch {
            do {
                // One that the review already took back is not /redo's to bring back.
                if try change(file, fullPath(file.path), .assistant(roots: editableRoots)) { done.append(file) }
            } catch {
                left.append(file)
                reasons.append(error.localizedDescription)
            }
        }
        let names = done.map { URL(fileURLWithPath: $0.path).lastPathComponent }.joined(separator: ", ")
        let lines = (done.isEmpty ? [] : [title(done) + names]) + reasons
        let text = lines.isEmpty ? "Nothing to change." : lines.joined(separator: "\n")
        tree.append(entry: ChatEntry(kind: .assistantText, text: text), parentId: nil)
        NotificationCenter.default.post(
            name: .agentFilesChanged, object: nil, userInfo: ["files": done.map { fullPath($0.path) }]
        )
        return (done, left)
    }

    // MARK: - Plan Mode

    func startPlanMode(description: String) {
        guard canChangeAssistantAccess else { return }
        chatMode = .plan
        executeMessage("/plan \(description)")
    }

    @discardableResult
    func recordPlannerPlanIfNeeded(from text: String?) -> Bool {
        guard let rawPlan = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              PlannerPlanParser.parse(rawPlan) != nil
        else {
            return false
        }
        if tree.lastActiveNode(where: {
            $0.entry.kind == .plannerPlan
                && $0.entry.text.trimmingCharacters(in: .whitespacesAndNewlines) == rawPlan
        }) != nil {
            return true
        }
        if let node = tree.lastActiveNode(where: {
            $0.entry.kind == .assistantText
                && $0.entry.text.trimmingCharacters(in: .whitespacesAndNewlines) == rawPlan
        }) {
            tree.updateEntry(id: node.id) { entry in
                entry.kind = .plannerPlan
                entry.text = rawPlan
                entry.isStreaming = false
            }
        } else {
            var entry = ChatEntry(kind: .plannerPlan, text: rawPlan)
            entry.origin = .system
            entry.stream = .conversation
            tree.append(entry: entry, parentId: nil)
        }
        return true
    }

    func finalizePlannerPlanIfNeeded() {
        guard chatMode == .plan else { return }
        if recordPlannerPlanIfNeeded(from: pipelineResultText) {
            return
        }
        let lastAssistantPlan = entries.reversed()
            .first { $0.kind == .assistantText || $0.kind == .plannerPlan }?
            .text
        if recordPlannerPlanIfNeeded(from: lastAssistantPlan) {
            return
        }
        guard let runRecordPath = currentRunRecordPath,
              let visibleText = HarnSessionInspector.visibleTextFromRunView(
                path: runRecordPath,
                projectRoot: projectRoot
              )
        else {
            return
        }
        _ = recordPlannerPlanIfNeeded(from: visibleText)
    }

    /// Capture a structured plan emitted via the unified-loop plan-mode
    /// `emit_plan` tool (#411). The plan-system prompt instructs the
    /// model to pass JSON shaped like `first_order_plan` so the existing
    /// `PlannerPlanCardView` already renders it. We canonicalize the
    /// payload as JSON, append it as a `plannerPlan` ChatEntry (or update
    /// the existing one when the model re-emits identical text mid-turn).
    func recordEmittedPlan(plan: [String: Any], rawText: String) {
        if applyDayPlanStatusUpdate(from: plan) {
            return
        }
        let canonical = canonicalPlanJSON(plan: plan, fallback: rawText)
        guard !canonical.isEmpty else { return }
        _ = recordPlannerPlanIfNeeded(from: canonical)
    }

    private func canonicalPlanJSON(plan: [String: Any], fallback: String) -> String {
        if !plan.isEmpty,
           JSONSerialization.isValidJSONObject(plan),
           let data = try? JSONSerialization.data(withJSONObject: plan, options: [.sortedKeys, .prettyPrinted]),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return fallback.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func approvePlannerPlan(entryID: UUID) {
        guard canChangeAssistantAccess, let node = tree.nodes[entryID],
              node.entry.kind == .plannerPlan,
              PlannerPlanParser.parse(node.entry.text) != nil
        else {
            return
        }
        tree.updateEntry(id: entryID) { entry in
            entry.toolResult = "approved"
        }
        pendingPlanApproval = true
        pendingPlanHandoff = PlannerPlanParser.document(node.entry.text).map(PlanHandoff.approved)
        defer {
            pendingPlanApproval = false
            pendingPlanHandoff = nil
        }
        chatMode = .agent
        // The plan travels as the turn's typed `approved_plan_document`, so the
        // pipeline reads it even when the Harn session opens fresh for the
        // turn. The message is plain and the transcript shows the plan card.
        sendMessage("Execute the approved plan.")
    }

    func askForPlannerPlanChanges(entryID: UUID, changeRequest: String) {
        guard let node = tree.nodes[entryID], node.entry.kind == .plannerPlan else { return }
        let trimmed = changeRequest.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = trimmed.isEmpty ? "Revise the plan before execution." : trimmed
        tree.updateEntry(id: entryID) { entry in
            entry.toolResult = "changes_requested"
        }
        chatMode = .plan
        // The bubble is the person's request; the plan under revision rides the
        // typed pipeline input.
        pendingPlanHandoff = PlannerPlanParser.document(node.entry.text).map(PlanHandoff.revision)
        defer { pendingPlanHandoff = nil }
        sendMessage(request, literal: true)
    }

    func discardPlannerPlan(entryID: UUID) {
        guard let node = tree.nodes[entryID], node.entry.kind == .plannerPlan else { return }
        tree.updateEntry(id: entryID) { entry in
            entry.toolResult = "discarded"
        }
        chatMode = .agent
    }

    // MARK: - Feedback

    func recordFeedback(rating: FeedbackRating, comment: String, service: FeedbackService = .shared) {
        let history = chatHistory
        // The session behind this transcript. A chat with none yet is rated
        // without being attached to any chat.
        let sessionID = representedSessionID
            ?? savedChatID.flatMap { history.conversation(id: $0)?.canonicalSessionID }
        let modelID = ModelRegistry.shared.selectedModelId
        let messageCount = messageHistory.count
        let tokenEstimate = estimatedTokensUsed
        let redactedComment = CredentialSecretValueRedactor.redactValues(in: comment)

        answer(from: { () -> Bool in
            do {
                var canonicalEventID: Int?
                if let sessionID {
                    canonicalEventID = try await history.appendCanonicalFeedback(
                        sessionID: sessionID,
                        rating: rating.rawValue,
                        comment: redactedComment,
                        modelID: modelID,
                        size: (messageCount, tokenEstimate)
                    )
                }
                service.record(FeedbackService.FeedbackInput(
                    rating: rating,
                    comment: redactedComment,
                    conversationId: sessionID ?? "",
                    modelId: modelID,
                    messageCount: messageCount,
                    tokenEstimate: tokenEstimate,
                    canonicalEventId: canonicalEventID
                ))
                return true
            } catch {
                return false
            }
        }, show: { [weak self] isRecorded in
            let emoji = rating == .good ? "Thumbs up" : "Thumbs down"
            let commentText = redactedComment.isEmpty ? "" : " — \(redactedComment)"
            let text = isRecorded ? "\(emoji) recorded\(commentText)" : L10n.Sessions.ratingNotSaved
            self?.tree.append(entry: ChatEntry(kind: .assistantText, text: text), parentId: nil)
        }, failure: { $0 ? nil : L10n.Sessions.ratingNotSaved })
    }
}
