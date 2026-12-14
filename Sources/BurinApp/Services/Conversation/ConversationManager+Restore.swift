//
//  ConversationManager+Restore.swift
//  burin
//

import Foundation
import BurinCore

extension ConversationManager {
    func restoreToolCall(_ entry: ToolCallEntry, mode: RestoreMode) {
        let toolCallId = entry.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !toolCallId.isEmpty else { return }
        guard let bridge = activeVMBridge else {
            appendToolCallRestoreNotice(toolCallId: toolCallId, mode: mode, result: .unavailable)
            return
        }

        let keepFirstMessageCount: Int?
        if mode.truncatesConversation {
            guard let count = transcriptStore.messageCount(beforeToolCall: toolCallId) else {
                appendToolCallRestoreNotice(toolCallId: toolCallId, mode: mode, result: .unavailable)
                return
            }
            keepFirstMessageCount = count
        } else {
            keepFirstMessageCount = nil
        }

        Task { [weak self] in
            do {
                let summary = try await bridge.restoreToolCall(
                    toolCallId: toolCallId,
                    mode: mode,
                    keepFirstMessageCount: keepFirstMessageCount
                )
                await MainActor.run {
                    guard let self else { return }
                    if let summary {
                        self.appendToolCallRestoreNotice(
                            toolCallId: toolCallId,
                            mode: mode,
                            result: .completed(summary)
                        )
                    } else {
                        self.appendToolCallRestoreNotice(
                            toolCallId: toolCallId,
                            mode: mode,
                            result: .unavailable
                        )
                    }
                }
            } catch {
                await MainActor.run {
                    self?.appendToolCallRestoreNotice(
                        toolCallId: toolCallId,
                        mode: mode,
                        result: .failed(error.localizedDescription)
                    )
                }
            }
        }
    }

    private func appendToolCallRestoreNotice(
        toolCallId: String,
        mode: RestoreMode,
        result: ToolCallRestoreNoticeResult
    ) {
        let subject = "\(mode.displayName) restore for tool call \(shortRestoreToolCallId(toolCallId))"
        let message: String
        switch result {
        case .completed(let summary):
            let details = restoreSummaryDetails(summary)
            if details.isEmpty {
                message = "\(subject) completed."
            } else {
                message = "\(subject) completed: \(details.joined(separator: "; "))."
            }
        case .unavailable:
            message = "\(subject) could not be sent."
        case .failed(let reason):
            message = "\(subject) failed: \(reason)."
        }

        var entry = ChatEntry(kind: .assistantText, text: message, stream: .activity)
        entry.origin = .system
        tree.append(entry: entry, parentId: nil)
        appendConversationLogEntry(entry)
    }

    private func restoreSummaryDetails(_ summary: HarnRestoreSummary) -> [String] {
        var details: [String] = []
        if let files = summary.files {
            let restored = countLabel(
                files.restoredPaths.count,
                singular: "path restored",
                plural: "paths restored"
            )
            if files.skippedPathsWithReasons.isEmpty {
                details.append(restored)
            } else {
                let skipped = countLabel(
                    files.skippedPathsWithReasons.count,
                    singular: "path skipped",
                    plural: "paths skipped"
                )
                details.append("\(restored), \(skipped)")
            }
        }
        if let transcript = summary.transcript {
            details.append(countLabel(
                transcript.removedMessageCount,
                singular: "transcript message removed",
                plural: "transcript messages removed"
            ))
        }
        return details
    }

    private func countLabel(_ count: Int, singular: String, plural: String) -> String {
        "\(count) \(count == 1 ? singular : plural)"
    }

    private func shortRestoreToolCallId(_ id: String) -> String {
        String(id.prefix(12))
    }
}

private enum ToolCallRestoreNoticeResult {
    case completed(HarnRestoreSummary)
    case unavailable
    case failed(String)
}
