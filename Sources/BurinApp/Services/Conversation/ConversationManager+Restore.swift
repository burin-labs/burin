//
//  ConversationManager+Restore.swift
//  burin
//
//  Undo the file changes of one step. The chat stays as it is.
//

import Foundation
import BurinCore

extension ConversationManager {
    /// The undo for a step that changed files. Harn holds the earlier contents
    /// only until the run that made the change ends, so there is none after that.
    func undoFileChanges(of step: ToolCallEntry) -> (() -> Void)? {
        guard undoBridge(for: step) != nil else { return nil }
        return { [weak self] in self?.applyUndo(of: step) }
    }

    private func undoBridge(for step: ToolCallEntry) -> HarnVMBridge? {
        guard isProcessing, let activeVMBridgeSince, step.startedAt >= activeVMBridgeSince,
              step.lifecycle == .completed,
              [.edit, .delete, .move].contains(step.kind ?? ToolPresentationRegistry.kind(forName: step.name))
        else { return nil }
        return activeVMBridge
    }

    private func applyUndo(of step: ToolCallEntry) {
        // The run can end while the question is on screen.
        let bridge = undoBridge(for: step)
        answer(from: { () -> (text: String, failed: Bool) in
            do {
                guard let summary = try await bridge?.restoreToolCall(toolCallId: step.id) else {
                    return (L10n.Rewind.undoStepTooLate, true)
                }
                return (Self.describeUndo(summary), !summary.skippedPathsWithReasons.isEmpty)
            } catch {
                return (L10n.Rewind.notRestored(error.localizedDescription), true)
            }
        }, show: { [weak self] result in
            self?.appendTurnRewindNotice(result.text)
        }, failure: { $0.failed ? $0.text : nil })
    }

    private static func describeUndo(_ summary: HarnToolCallRestoreSummary) -> String {
        let restored = summary.restoredPaths, skipped = summary.skippedPathsWithReasons
        guard !restored.isEmpty || !skipped.isEmpty else { return L10n.Rewind.filesUnchanged }
        return [
            restored.isEmpty ? nil : L10n.Rewind.restoredFiles(restored.count, paths: restored.joined(separator: ", ")),
            skipped.isEmpty ? nil : L10n.Rewind.failedFiles(
                skipped.count, paths: skipped.map { "\($0.path) (\($0.reason))" }.joined(separator: ", ")
            )
        ].compactMap { $0 }.joined(separator: " ")
    }
}
