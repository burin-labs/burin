//
//  ConversationManager+Restore.swift
//  burin
//
//  Undo the file changes of one step. The chat stays as it is.
//

import Foundation
import BurinCore

extension ConversationManager {
    /// The review holds the original text until the run ends.
    func undoFileChanges(of step: ToolCallEntry) -> (() -> Void)? {
        guard isProcessing, activeVMBridge != nil, step.lifecycle == .completed,
              let tools = toolExecutor, tools.hasChanges(forStep: step.id) else { return nil }
        let generation = executionGeneration
        return { [weak self, weak tools] in
            guard let self else { return }
            guard self.isProcessing, self.activeVMBridge != nil, self.executionGeneration == generation,
                  let tools, self.toolExecutor === tools else {
                self.appendTurnRewindNotice(L10n.Rewind.undoStepTooLate)
                return
            }
            self.applyUndo(of: step.id, with: tools)
        }
    }

    private func applyUndo(of id: String, with tools: ToolExecutor) {
        let writer = ProjectFile.Writer.assistant(roots: tools.writableRoots)
        var restored: [String] = []
        var skipped: [String] = []
        tools.undoChanges(forStep: id) { file in
            do {
                try ReviewedFile.undo(file, by: writer)
                restored.append(file.fullPath)
                return true
            } catch {
                skipped.append(error.localizedDescription)
                return false
            }
        }
        var lines: [String] = []
        if !restored.isEmpty {
            let names = restored.map { ReviewedFile.shown($0, by: writer) }
            lines.append(L10n.Rewind.restoredFiles(names.count, paths: names.joined(separator: ", ")))
            NotificationCenter.default.post(name: .agentFilesChanged, object: nil, userInfo: ["files": restored])
        }
        if !skipped.isEmpty { lines.append(L10n.Rewind.failedFiles(skipped.count, paths: skipped.joined(separator: ", "))) }
        appendTurnRewindNotice(lines.isEmpty ? L10n.Rewind.filesUnchanged : lines.joined(separator: " "))
    }
}
