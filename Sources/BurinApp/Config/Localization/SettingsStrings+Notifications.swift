//
//  SettingsStrings+Notifications.swift
//  burin
//

import Foundation

extension SettingsL10n {
    enum Notifications {
        static let tabTitle = String(localized: "Notifications")
        static let sectionTitle = String(localized: "Notifications")
        static let sectionHelp = String(localized: "Get a desktop notification when an agent session finishes or is waiting for your input. These preferences are shared with the Burin terminal app.")

        static let enabled = String(localized: "Enable notifications")
        static let enabledHelp = String(localized: "Master switch. When off, Burin never raises a system notification.")

        static let eventsHeader = String(localized: "Notify me when")
        static let turnComplete = String(localized: "A turn finishes")
        static let turnCompleteHelp = String(localized: "The agent completes a turn successfully.")
        static let needsInput = String(localized: "A session needs my input")
        static let needsInputHelp = String(localized: "The agent is waiting on an approval or a question. Always shown, even when Burin is in front.")
        static let failed = String(localized: "A turn fails")
        static let failedHelp = String(localized: "The agent run ends with an error.")

        static let channelsHeader = String(localized: "How to notify")
        static let desktop = String(localized: "Desktop notification")
        static let desktopHelp = String(localized: "Show a banner in macOS Notification Center.")
        static let permissionDenied = String(localized: "macOS notifications are turned off for Burin. Enable them in System Settings > Notifications.")
        static let authorizationFailed = String(localized: "macOS couldn't authorize Burin notifications. Check System Settings > Notifications.")
        static let sound = String(localized: "Play sound")
        static let soundHelp = String(localized: "Play a subtle system sound when an agent run completes, fails, or is cancelled.")

        static let onlyWhenUnfocused = String(localized: "Only when Burin is in the background")
        static let onlyWhenUnfocusedHelp = String(localized: "Suppress turn-finished and failure notifications while Burin is the frontmost app. Input requests are always shown.")
    }
}
