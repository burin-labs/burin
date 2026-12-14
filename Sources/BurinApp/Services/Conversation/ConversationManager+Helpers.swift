//
//  ConversationManager+Helpers.swift
//  burin
//
//  Utility methods: undo/redo, plan mode, git helpers, tool labels,
//  reflection, message management, and conversation persistence.
//

import Foundation
import BurinCore
import LSPClient

extension ConversationManager {

    // MARK: - Undo / Redo

    func undoLastEdits() {
        guard !lastEditBatch.isEmpty else {
            tree.append(entry: ChatEntry(kind: .userMessage, text: "/undo", origin: .ideUser), parentId: nil)
            tree.append(entry: ChatEntry(kind: .assistantText, text: "Nothing to undo — no recent edits."), parentId: nil)
            return
        }

        tree.append(entry: ChatEntry(kind: .userMessage, text: "/undo", origin: .ideUser), parentId: nil)

        var reverted: [String] = []
        var failed: [String] = []

        for change in lastEditBatch {
            let resolvedPath = change.path.hasPrefix("/") ? change.path : (projectRoot as NSString).appendingPathComponent(change.path)
            do {
                try change.oldContent.write(toFile: resolvedPath, atomically: true, encoding: .utf8)
                reverted.append(URL(fileURLWithPath: change.path).lastPathComponent)
            } catch {
                failed.append("\(URL(fileURLWithPath: change.path).lastPathComponent): \(error.localizedDescription)")
            }
        }

        var message = ""
        if !reverted.isEmpty {
            message += "Reverted \(reverted.count) file(s): \(reverted.joined(separator: ", "))"
        }
        if !failed.isEmpty {
            message += "\nFailed to revert: \(failed.joined(separator: ", "))"
        }

        tree.append(entry: ChatEntry(kind: .assistantText, text: message), parentId: nil)

        // Notify editor to reload
        let paths = lastEditBatch.map { $0.path }
        NotificationCenter.default.post(
            name: .agentFilesChanged,
            object: nil,
            userInfo: ["files": paths]
        )

        undoneEditBatch = lastEditBatch
        lastEditBatch = []
    }

    func redoLastEdits() {
        guard !undoneEditBatch.isEmpty else {
            tree.append(entry: ChatEntry(kind: .userMessage, text: "/redo", origin: .ideUser), parentId: nil)
            tree.append(entry: ChatEntry(kind: .assistantText, text: "Nothing to redo."), parentId: nil)
            return
        }

        tree.append(entry: ChatEntry(kind: .userMessage, text: "/redo", origin: .ideUser), parentId: nil)

        var reapplied: [String] = []
        var failed: [String] = []
        for change in undoneEditBatch {
            let resolvedPath = change.path.hasPrefix("/") ? change.path : (projectRoot as NSString).appendingPathComponent(change.path)
            do {
                try change.newContent.write(toFile: resolvedPath, atomically: true, encoding: .utf8)
                reapplied.append(URL(fileURLWithPath: change.path).lastPathComponent)
            } catch {
                failed.append("\(URL(fileURLWithPath: change.path).lastPathComponent): \(error.localizedDescription)")
            }
        }

        var message = ""
        if !reapplied.isEmpty {
            message += "Re-applied changes to: \(reapplied.joined(separator: ", "))"
        }
        if !failed.isEmpty {
            message += "\nFailed to redo: \(failed.joined(separator: ", "))"
        }
        tree.append(entry: ChatEntry(kind: .assistantText, text: message), parentId: nil)

        NotificationCenter.default.post(
            name: .agentFilesChanged,
            object: nil,
            userInfo: ["files": undoneEditBatch.map { $0.path }]
        )

        lastEditBatch = undoneEditBatch
        undoneEditBatch = []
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

    func recordFeedback(rating: FeedbackRating, comment: String) {
        let history = ChatHistoryService.shared
        let conversationId = history.activeCanonicalSessionID()
            ?? history.activeConversationId?.uuidString
            ?? UUID().uuidString
        let modelID = ModelRegistry.shared.selectedModelId
        let messageCount = messageHistory.count
        let tokenEstimate = estimatedTokensUsed
        let redactedComment = CredentialSecretValueRedactor.redactValues(in: comment)

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let canonicalEventID = try await history.appendCanonicalFeedback(
                    rating: rating.rawValue,
                    comment: redactedComment,
                    modelID: modelID,
                    messageCount: messageCount,
                    tokenEstimate: tokenEstimate
                )
                FeedbackService.shared.record(FeedbackService.FeedbackInput(
                    rating: rating,
                    comment: redactedComment,
                    conversationId: conversationId,
                    modelId: modelID,
                    messageCount: messageCount,
                    tokenEstimate: tokenEstimate,
                    canonicalEventId: canonicalEventID
                ))

                let emoji = rating == .good ? "Thumbs up" : "Thumbs down"
                let commentText = redactedComment.isEmpty ? "" : " — \(redactedComment)"
                self.tree.append(
                    entry: ChatEntry(kind: .assistantText, text: "\(emoji) recorded\(commentText)"),
                    parentId: nil
                )
            } catch {
                self.tree.append(
                    entry: ChatEntry(
                        kind: .assistantText,
                        text: "Feedback was not recorded because the canonical session service is unavailable."
                    ),
                    parentId: nil
                )
            }
        }
    }

    // MARK: - Helpers

    func gitBranch() -> String? {
        guard let executable = WorkspaceGit.executable() else { return nil }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = executable
        process.arguments = ["-C", projectRoot, "rev-parse", "--abbrev-ref", "HEAD"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try ChildProcessLaunch.launch(process)
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch { return nil }
    }
}
