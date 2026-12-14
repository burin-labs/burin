//
//  ConversationManager+WorkerControl.swift
//  burin
//
//  Bridges `WorkerControlIntent` notifications from the Background Tasks
//  sidebar into the active conversation. Cancellations surface as a system
//  note in the activity stream; continue/retask intents become user-message
//  agent sends so the parent loop can decide whether to spawn / resume a
//  delegated worker via its existing skills.
//

import Foundation

extension ConversationManager {

    func startObservingWorkerControlIntents() {
        // Tear down any existing observation so the call is reentrancy-safe.
        if let token = workerControlObserverToken {
            NotificationCenter.default.removeObserver(token)
        }
        let token = NotificationCenter.default.addObserver(
            forName: .workerControlIntent,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let intent = WorkerControlIntent.from(userInfo: notification.userInfo) else {
                return
            }
            Task { @MainActor [weak self] in
                self?.handleWorkerControlIntent(intent)
            }
        }
        workerControlObserverToken = token
    }

    func handleWorkerControlIntent(_ intent: WorkerControlIntent) {
        switch intent.kind {
        case .cancel:
            appendCancellationActivity(for: intent)
        case .continue:
            sendComposedDirective(prompt: continuePrompt(for: intent), displayText: "Continue worker, \(intent.workerName)")
        case .retask:
            sendComposedDirective(prompt: retaskPrompt(for: intent), displayText: "New task from worker, \(intent.workerName)")
        }
    }

    // MARK: - Cancellation surfacing

    private func appendCancellationActivity(for intent: WorkerControlIntent) {
        let detail = intent.instruction?.isEmpty == false
            ? " Reason: \(intent.instruction ?? "")"
            : ""
        let text = "Cancellation requested for worker '\(intent.workerName)'. The pipeline will stop at its next safe checkpoint.\(detail)"
        var entry = ChatEntry(kind: .assistantText, text: text, stream: .activity)
        entry.origin = .system
        tree.append(entry: entry, parentId: nil)
        appendConversationLogEntry(entry)
    }

    // MARK: - Continue / Retask composition

    private func sendComposedDirective(prompt: String, displayText: String) {
        // Route through `sendMessage` so the prompt picks up the standard
        // queueing / interception rules (e.g. `pendingChatDebugLaunch`).
        sendMessage(prompt, displayText: displayText)
    }

    private func continuePrompt(for intent: WorkerControlIntent) -> String {
        let summary = trimmedSummary(intent.summary, fallback: intent.originalTask)
        var lines: [String] = [
            "Continue delegated worker '\(intent.workerName)' (worker_id: \(intent.workerId)).",
            "Original task: \(intent.originalTask)",
            "Last result: \(summary)",
            "",
            "Follow-up instruction:",
            intent.instruction ?? ""
        ]
        lines.append("")
        lines.append(
            "Resume by reusing the worker's existing context (worktree, transcript, artifacts). "
            + "If the prior worker is no longer running, spawn a new sub-agent run that inherits "
            + "the previous context and applies the follow-up."
        )
        return lines.joined(separator: "\n")
    }

    private func retaskPrompt(for intent: WorkerControlIntent) -> String {
        let summary = trimmedSummary(intent.summary, fallback: intent.originalTask)
        let lines: [String] = [
            "Spawn a new child worker derived from '\(intent.workerName)' (worker_id: \(intent.workerId)).",
            "Source task: \(intent.originalTask)",
            "Source summary: \(summary)",
            "",
            "New task for the child worker:",
            intent.instruction ?? "",
            "",
            "The new worker should be launched as a sibling delegated task (sub_agent_run) and reference "
            + "the source worker's lineage so the IDE can render it as a child of '\(intent.workerName)'."
        ]
        return lines.joined(separator: "\n")
    }

    private func trimmedSummary(_ summary: String, fallback: String) -> String {
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = trimmed.isEmpty ? fallback : trimmed
        let limit = 600
        if value.count <= limit { return value }
        return String(value.prefix(limit)) + "..."
    }
}
