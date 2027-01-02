//
//  Strings+Sessions.swift
//  burin
//

import Foundation

extension L10n {
    enum Sessions {
        static let title = String(localized: "Sessions")
        static let new = String(localized: "New session")
        static let close = String(localized: "Close sessions panel")
        static let emptyTitle = String(localized: "No sessions yet")
        static let emptyHint = String(localized: "Start a new session to begin.")
        static let sessionNamePlaceholder = String(localized: "Session name")
        static let open = String(localized: "Open session")
        static let rename = String(localized: "Rename session")
        static let delete = String(localized: "Delete session")
        static let cancel = String(localized: "Cancel")
        static let deleteMessage = String(localized: "This removes the saved session and its history.")
        static func notDeleted(_ title: String) -> String {
            String(localized: "“\(title)” could not be deleted. It is still saved on this Mac.")
        }
        static func notRenamed(_ title: String) -> String {
            String(localized: "“\(title)” could not be renamed.")
        }
        static let goalNotSaved = String(localized: "The goal could not be saved.")
        static let ratingNotSaved = String(localized: "The rating could not be saved.")
        static let noMessages = String(localized: "No messages yet")
        static func deleteTitle(_ title: String) -> String {
            String(localized: "Delete \(title)?")
        }
        static func openTitle(_ title: String) -> String {
            String(localized: "Open \(title)")
        }
        static func renameTitle(_ title: String) -> String {
            String(localized: "Rename \(title)")
        }
        static func relatedTo(_ sessionID: String) -> String {
            String(localized: "Based on \(sessionID)")
        }
    }

    /// The right-hand pane that lists every agent run in scope. "Sessions"
    /// alone already names the chat's saved-conversation drawer above.
    enum AgentSessions {
        static let title = String(localized: "Agent sessions")
        static let showHelp = String(localized: "Show agent sessions")
        static let hideHelp = String(localized: "Hide agent sessions")
        static let empty = String(localized: "No agent sessions yet")
        static let filter = String(localized: "Filter")
        static let debug = String(localized: "Debug")
        static let debugHelp = String(localized: "Show intermediate agent prose (thoughts, system notes, tool details) as chat bubbles alongside user-visible replies.")
        static let markdown = String(localized: "Markdown")
        static let raw = String(localized: "Raw")
        static let renderModeLabel = String(localized: "Transcript format")
        static let agentKind = String(localized: "Agent")
        static let notebookCellKind = String(localized: "Notebook cell")
        static let debugLaunchKind = String(localized: "Debug run")
        static let noTranscript = String(localized: "No transcript yet.")
        static let onlyIntermediateSteps = String(localized: "Only intermediate steps so far. Turn on Debug to see them.")
        static let filterHelp = String(localized: "Filter sessions by title, task, or model")
        static let renderModeHelp = String(localized: "Show each transcript as formatted messages (Markdown) or as the raw session record (Raw)")
        static let untitledChat = String(localized: "Chat")
        static let running = String(localized: "Running")
        static let starting = String(localized: "Starting")
        static let paused = String(localized: "Paused")
        static let finished = String(localized: "Finished")
        static let stopped = String(localized: "Stopped")
        static let failed = String(localized: "Failed")
        static let failedNoReason = String(localized: "This session stopped with an error. Open it to see the transcript.")
        static let dismissFailure = String(localized: "Dismiss")
        static let dismissFailureHelp = String(localized: "Stop highlighting this failure")
        static func failedBecause(_ reason: String) -> String {
            String(localized: "Failed: \(reason)")
        }
        static func attachedTitle(_ sessionID: String) -> String {
            String(localized: "Attached session \(sessionID)")
        }
        static func runRecord(_ path: String) -> String {
            String(localized: "Run record: \(path)")
        }
    }
}
