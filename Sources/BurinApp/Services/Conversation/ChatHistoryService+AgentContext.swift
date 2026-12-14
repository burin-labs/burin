//
//  ChatHistoryService+AgentContext.swift
//  burin
//
//  Auto agent-context notes.
//

import Foundation
import os
import BurinCore

extension ChatHistoryService {

    // MARK: - Auto Agent Context Save

    /// Auto-save an agent context summary after significant edits.
    /// Called by ConversationManager when 3+ file changes happen in one turn.
    func autoSaveAgentContext(filesModified: [String], summary: String, projectRoot: String) {
        let burinDir = (projectRoot as NSString).appendingPathComponent(".burin")
        let memoryPath = (burinDir as NSString).appendingPathComponent("agent-context.md")

        do {
            try BurinGitignoreManager.ensureProjectBurinDirectory(projectRoot: projectRoot)
        } catch {
            chatHistoryLogger.error("Failed to create agent context directory \(burinDir, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return
        }

        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm"
        let timestamp = dateFormatter.string(from: Date())

        let section = """

        ## Session \(timestamp)

        **Files modified:** \(filesModified.joined(separator: ", "))

        \(summary)
        """

        do {
            if let existing = readOptionalTextFile(atPath: memoryPath) {
                let updated = existing + "\n" + section
                try updated.write(toFile: memoryPath, atomically: true, encoding: .utf8)
            } else {
                let initial = "# Agent Context\n\nAuto-generated notes from agent sessions.\n" + section
                try initial.write(toFile: memoryPath, atomically: true, encoding: .utf8)
            }
        } catch {
            chatHistoryLogger.error("Failed to save agent context note \(memoryPath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
        }
    }

    func readOptionalTextFile(atPath path: String) -> String? {
        do {
            return try String(contentsOfFile: path, encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            chatHistoryLogger.error("Failed to read optional chat history file \(path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return nil
        }
    }
}
