//
//  SettingsStrings+Privacy.swift
//  BurinApp
//

import Foundation

extension SettingsL10n {
    enum Privacy {
        static let onboardingTitle = String(localized: "Allow online AI?")
        static let onboardingHelp = String(localized: "Online AI receives your question and the files included with it. You can change this choice in Settings.")
        static let onlineTitle = String(localized: "Allow online AI")
        static let onlineHelp = String(localized: "Use the model providers you set up with your own keys. Each provider bills you directly.")
        static let deviceOnlyHelp = String(localized: "Keep AI requests on this Mac.")
        static let advancedChoices = String(localized: "More privacy choices")
        static let tabTitle = String(localized: "Privacy")
        static let inferenceSectionTitle = String(localized: "Where model requests may go")
        static let inferenceHelp = String(localized: "These choices apply when a run starts. Stop ongoing runs before tightening them. Choose a ready model separately.")
        static let localOnlyTitle = String(localized: "On this Mac only")
        static let unsavedHelp = String(localized: "Until you choose, model requests stay on this Mac. Hosted models receive your prompts and relevant code only after you allow a hosted destination below.")
        static let localOnlyHelp = String(localized: "Model requests stay on this Mac.")
        static let hostedOpenWeightTitle = String(localized: "Open-weight hosted models")
        static let hostedOpenWeightHelp = String(localized: "Also allow configured hosted models with open weights.")
        static let anyHostedTitle = String(localized: "Any configured hosted model")
        static let anyHostedHelp = String(localized: "Also allow other configured model providers, if each one can show it does not train on your requests.")
        static let trainingDiscountTitle = String(localized: "Allow training-based discounts")
        static let trainingDiscountHelp = String(localized: "Off by default. Turning this on may allow a provider to use requests for training in exchange for lower prices.")
        static let saveError = String(localized: "Could not save privacy choices. Check that your Burin settings file is writable.")
        static let readError = String(localized: "Could not read privacy choices. Model requests cannot start until the privacy settings are repaired.")
        static let choiceRequired = String(localized: "Choose where your source code may be sent before continuing.")
        static let sectionTitle = String(localized: "Local project history")
        static let sectionHelp = String(localized: "Saved chats, tool results, diffs, and prompt history stay on this Mac. A chat is removed once it has not been used for the chosen time. Tool results, diffs, and logs go by when they were written.")
        static let openProjectHelp = String(localized: "Open a project to manage its local history.")
        static let keepHistory = String(localized: "Keep history")
        static let days = String(localized: "Days")
        static let forever = String(localized: "Forever")
        static let dayUnit = String(localized: "days")
        static let apply = String(localized: "Apply")
        static let readingPolicy = String(localized: "Reading this project's local history policy…")
        static let forgetTitle = String(localized: "Forget this project’s history")
        static let forgetHelp = String(localized: "Permanently removes saved sessions and local tool output for this project.")
        static let forgetButton = String(localized: "Forget history…")
        static let forgetConfirmationTitle = String(localized: "Forget this project’s history?")
        static let cancel = String(localized: "Cancel")
        static let forgetConfirmationButton = String(localized: "Forget history")
        static let forgetConfirmationHelp = String(localized: "This permanently removes this project’s saved sessions, tool results, diffs, and prompt history from this Mac. Recorded runs stay. Replies still running in this project will be stopped.")

        static let helperUnavailable = String(localized: "The local history helper is not available in this build.")
        static let operationFailed = String(localized: "The local history operation failed.")
        static let invalidResponse = String(localized: "The local history helper returned an unreadable response.")
        static func unsupportedReceiptVersion(_ version: Int) -> String {
            String(localized: "The local history helper returned unsupported receipt version \(version).")
        }
        static let unexpectedProject = String(localized: "The local history helper returned a receipt for a different project.")
        static let historyInUse = String(localized: "This project’s history is still in use, so nothing was deleted. Wait a moment and try again.")
        static let operationSuperseded = String(localized: "The open project changed before the local history operation finished.")
    }
}
