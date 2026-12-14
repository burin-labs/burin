//
//  Strings+EditorChrome.swift
//  burin
//

import Foundation

extension L10n {
    enum StatusBarExt {
        static let revealProjectRoot = String(localized: "Reveal project root in Finder")
        static let revealProjectRootHint = String(localized: "Reveal the project root in Finder")
        static let acpNotebook = String(localized: "Agent session notebook")
        static let acpNotebookHint = String(localized: "Open the session notebook for the running agent")
        static let previousLocationHint = String(localized: "Jump to the previous cursor or file location")
        static let nextLocationHint = String(localized: "Jump to the next cursor or file location")
        static let recoveryCopiesSettingsHint = String(localized: "Manage recovery copies")
        static let openAIPanelHint = String(localized: "Open the AI chat panel")
        static let pendingEditsHint = String(localized: "Open the pending edits popover")
        static let checkpointsHint = String(localized: "Open the edit checkpoints popover")
        static let notificationsHint = String(localized: "Open the notifications center")
        static let aboutHint = String(localized: "Open the about window")
        static func projectRoot(_ name: String) -> String { String(localized: "Project root \(name)") }
        static func currentModel(_ name: String) -> String { String(localized: "Current model: \(name)") }
        static func currentModelHelp(_ name: String) -> String {
            String(localized: "Current model: \(name) — Click to open AI panel (⌘B)")
        }
        static func notifications(_ unreadCount: Int) -> String {
            String(localized: "Notifications, \(unreadCount) unread")
        }
        static func notificationsHelp(_ unreadCount: Int) -> String {
            String(localized: "Notifications (\(unreadCount) unread)")
        }
    }

    enum ProblemPanelExt {
        static let search = String(localized: "Search problems")
        static let toggleFilterHint = String(localized: "Toggle this severity filter")
        static let searchHint = String(localized: "Filter problems by file path or message text")
        static let collapseSectionsHint = String(localized: "Collapse or expand every file section in the problems panel")
        static func severityFilter(_ label: String, count: Int, isEnabled: Bool) -> String {
            let state = isEnabled ? String(localized: "enabled") : String(localized: "disabled")
            return String(localized: "\(label), items: \(count), \(state)")
        }
        static func problemSummary(errors: Int, warnings: Int) -> String {
            String(localized: "Errors: \(errors), warnings: \(warnings)")
        }
        static func fileHeader(_ name: String, count: Int) -> String {
            String(localized: "\(name), \(count) problems")
        }
    }

    enum AccessibilityExt {
        static let findText = String(localized: "Find text")
        static let replaceText = String(localized: "Replace text")
    }

    enum FindReplaceChrome {
        static let searchHint = String(localized: "Enter text to search in the current file")
        static let previousHint = String(localized: "Jump to the previous search result")
        static let nextHint = String(localized: "Jump to the next search result (Enter)")
        static let closeHint = String(localized: "Close the find and replace bar (Esc)")
        static let showReplaceHint = String(localized: "Show the replacement field")
        static let hideReplaceHint = String(localized: "Hide the replacement field")
        static let matchCaseHint = String(localized: "Match letter case exactly")
        static let wholeWordHint = String(localized: "Match whole words, excluding parts of identifiers")
        static let regexHint = String(localized: "Use regular expressions; replacements can refer to captures with $1, $2…")
        static let allCursors = String(localized: "All cursors at matches")
        static let allCursorsHint = String(localized: "Select every match as an editor cursor for simultaneous editing")
        static let replaceHint = String(localized: "Enter replacement text for the current search")
        static let replaceCurrentHint = String(localized: "Replace the currently selected search result")
        static let replaceAllHint = String(localized: "Replace all matches in the current document")
        static func replacedCount(_ count: Int) -> String {
            String(localized: "Replaced \(count)")
        }
    }

    enum EditorHelpers {
        static let renameSymbol = String(localized: "Rename Symbol")
        static let newNamePlaceholder = String(localized: "New name")
        static let goToLine = String(localized: "Go to Line")
        static let go = String(localized: "Go")
        static func references(_ count: Int) -> String {
            String(localized: "References (\(count))")
        }
        static func lineNumberPlaceholder(_ count: Int) -> String {
            String(localized: "Line number (1–\(count))")
        }
        static func lineOutOfRange(_ count: Int) -> String {
            String(localized: "Line must be between 1 and \(count)")
        }
    }
}
