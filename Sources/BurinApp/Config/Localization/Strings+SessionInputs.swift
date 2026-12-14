import Foundation

extension L10n {
    enum SessionInputs {
        static let title = String(localized: "Secrets & variables")
        static let help = String(localized: "Add secrets and environment variables for this conversation")
        static let secrets = String(localized: "Secrets")
        static let variables = String(localized: "Variables")
        static let saved = String(localized: "Saved")
        static let secretHint = String(localized: "The agent sees each secret's name. Burin supplies its value only when a tool uses it.")
        static let variableHint = String(localized: "Variable names and values are visible to the agent.")
        static let emptySecrets = String(localized: "No secrets in this conversation")
        static let emptyVariables = String(localized: "No variables in this conversation")
        static let emptySaved = String(localized: "No saved inputs")
        static let addSecret = String(localized: "Add secret")
        static let addVariable = String(localized: "Add variable")
        static let name = String(localized: "Name")
        static let value = String(localized: "Value")
        static let paste = String(localized: "Paste")
        static let pasteHelp = String(localized: "Paste a secret without adding it to the conversation")
        static let options = String(localized: "Options")
        static let keepFor = String(localized: "Keep for")
        static let thisSession = String(localized: "This session")
        static let duration = String(localized: "A set time")
        static let saveSecurely = String(localized: "Save securely")
        static let minutes = String(localized: "Minutes")
        static let sessionHint = String(localized: "Discarded when you close or clear this conversation. Saved chat history does not retain it.")
        static let savedHint = String(localized: "Saved in your secure credential store. You choose which conversations may use it.")
        static let defaultRetention = String(localized: "Use this lifetime for new entries")
        static let restrictWebsites = String(localized: "Limit to websites")
        static let websites = String(localized: "Websites")
        static let websitesHint = String(localized: "Used only in HTTPS requests to these exact websites. Unavailable to commands.")
        static let commandsHint = String(localized: "Commands you approve can use this secret. Burin masks its value in tool output.")
        static let eraseClipboard = String(localized: "Erase clipboard after adding")
        static let clipboardHint = String(localized: "Clears only the text you pasted, if the clipboard is unchanged. Clipboard history apps keep their own copies.")
        static let remove = String(localized: "Remove from conversation")
        static let replace = String(localized: "Replace value")
        static let useSaved = String(localized: "Use in this conversation")
        static let deleteSaved = String(localized: "Delete saved input")
        static let done = String(localized: "Done")
        static let cancel = String(localized: "Cancel")
        static let add = String(localized: "Add")
        static let adding = String(localized: "Adding…")
        static let pendingSync = String(localized: "Saved your change in this window. The current run could not receive it and has been stopped. Send another message to retry.")
        static let remoteRemovalFailed = String(localized: "Could not remove this window’s inputs from the attached session. Close that session on its server to revoke them.")
        static let genericError = String(localized: "Could not add this input. Your draft is still here.")
        static func activeCount(_ count: Int) -> String {
            count == 1
                ? String(localized: "1 item")
                : String(localized: "\(count) items")
        }
        static func buttonTitle(_ count: Int) -> String {
            count == 0 ? title : String(localized: "Secrets & variables (\(count))")
        }
        static func expires(_ date: Date) -> String { String(localized: "Until \(date.formatted(date: .omitted, time: .shortened))") }
    }
}
