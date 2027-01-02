import Foundation

extension L10n {
    enum Rewind {
        static let nothingToRewind = String(localized: "Nothing to rewind yet: no earlier message in this conversation can be forked.")
        static let messageUnavailable = String(localized: "That message can no longer be rewound to.")
        static let conversationChanged = String(localized: "Could not rewind: the conversation changed since the preview.")
        static let previewChanged = String(localized: "Files changed since the preview. Review the updated rewind before applying it.")
        static let openFailed = String(localized: "Could not open the rewound conversation. Files were not changed.")
        static let completed = String(localized: "Rewound to before that message. The earlier conversation stays available as its own branch.")
        static let filesUnchanged = String(localized: "Files were not changed.")
        static let fileCheckUnavailable = String(localized: "Burin could not check the files for that message.")
        static let noFileRecord = String(localized: "No file record was saved for that message, so files cannot be restored.")
        static let captureFailed = String(localized: "Files could not be recorded when that message was sent, so they cannot be restored.")
        static let unfinishedTool = String(localized: "A tool from this conversation never finished, so which files it changed is unknown.")
        static let incompleteFileHistory = String(localized: "Some file changes after that message could not be traced, so files cannot be restored safely.")
        static let folderChanged = String(localized: "The project folder changed since that message, so files cannot be restored.")
        static let needsRepository = String(localized: "Restoring files needs the project to be a git repository.")
        static let gitUnavailable = String(localized: "Restoring files needs git, which could not be run.")
        static let trackingUnavailable = String(localized: "This runtime does not record files for rewind, so files cannot be restored.")
        static let cannotRestore = String(localized: "Files cannot be restored for that message.")
        static let filesNotRestored = String(localized: "Files were not restored.")
        static let noConversationChanges = String(localized: "No files changed by this conversation since that message.")
        static let restoredGroup = String(localized: "Restored to earlier contents")
        static let recreatedGroup = String(localized: "Put back after being deleted")
        static let removedGroup = String(localized: "Removed: created later")
        static let keptGroup = String(localized: "Kept: changed outside this conversation")
        static let failedGroup = String(localized: "Cannot be restored")
        static let checking = String(localized: "Checking which files changed since that message...")
        static let noFilesChanged = String(localized: "No files changed since that message.")
        static let dontShowAgain = String(localized: "Don't show this again")
        static var dontShowAgainHelp: String {
            format(
                String(localized: "Rewind straight away next time with the choice you make now. Change it in %@ > %@."),
                String(localized: "Settings"), String(localized: "Agent")
            )
        }
        static let conversationOnly = String(localized: "Conversation only")
        static let withFiles = String(localized: "Rewind with files")
        static let rewind = String(localized: "Rewind")
        static let toBeforeMessage = String(localized: "Rewind to before this message")
        static let branchAvailable = String(localized: "The current conversation stays available as its own branch.")
        static let askFirst = String(localized: "Ask first")
        static let waitBeforeSending = String(localized: "Wait for the rewind to finish before sending.")
        static let undoStep = String(localized: "Undo this step's file changes")
        static let undoStepWarning = String(
            localized: "Only files change; the chat stays as it is. Later changes to the same files are lost too."
        )
        static let undoStepTooLate = String(localized: "This step can no longer be undone. Files were not changed.")

        static func forkFailed(_ detail: String) -> String {
            format(String(localized: "Could not fork the conversation before that message (%@). Nothing was changed."), detail)
        }

        static func finishedElsewhere(_ title: String) -> String {
            format(String(localized: "The rewind of “%@” finished in its own branch after you switched away."), title)
        }

        static func branchName(_ title: String) -> String {
            format(String(localized: "%@ (rewound)"), title)
        }

        static func fileCheckFailed(_ detail: String) -> String {
            format(String(localized: "Burin could not check the files for that message: %@"), detail)
        }

        static func restoreInterrupted(_ detail: String) -> String {
            format(String(localized: "Restoring files stopped partway (%@)."), detail)
        }

        static func interruptedResult(_ reason: String) -> String {
            format(String(localized: "%@ Some files may have been restored; check them before continuing."), reason)
        }

        static func notRestored(_ reason: String) -> String {
            format(String(localized: "Files were not restored: %@"), reason)
        }

        static func restoredFiles(_ count: Int, paths: String) -> String {
            format(String(localized: "Restored files (%lld): %@."), Int64(count), paths)
        }

        static func keptFiles(_ count: Int, paths: String) -> String {
            format(String(localized: "Kept files changed outside this conversation (%lld): %@."), Int64(count), paths)
        }

        static func failedFiles(_ count: Int, paths: String) -> String {
            format(String(localized: "Could not restore files (%lld): %@."), Int64(count), paths)
        }

        static func cannotUndo(_ effects: String) -> String {
            format(String(localized: "Cannot be undone: %@."), effects)
        }

        static func networkCalls(_ count: Int) -> String {
            format(String(localized: "Network calls: %lld"), Int64(count))
        }

        static func desktopActions(_ count: Int) -> String {
            format(String(localized: "Desktop actions: %lld"), Int64(count))
        }

        static func filesWillStay(_ reason: String) -> String {
            format(String(localized: "%@ Files will stay as they are."), reason)
        }

        static func irreversibleActions(_ effects: String) -> String {
            format(String(localized: "Actions after that message: %@. Rewinding cannot undo them."), effects)
        }

        static func settingSaveFailed(_ detail: String) -> String {
            format(String(localized: "Could not save this setting: %@"), detail)
        }

        private static func format(_ template: String, _ arguments: CVarArg...) -> String {
            String(format: template, locale: Locale.current, arguments: arguments)
        }
    }
}
