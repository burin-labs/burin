//
//  ProjectPrograms.swift
//  BurinApp
//
//  Tests, debuggers, formatters and setup commands run code the project wrote,
//  so each one asks here before it starts.
//

import BurinCore

enum ProjectPrograms {
    static let needsTrustMessage = String(localized: "Trust this folder to run its code.")

    /// Whether `directory` may run its own code. Says why when it may not.
    @MainActor
    static func mayRun(in directory: String) -> Bool {
        if WorkspaceTrustStore.shared.allowsProjectPrograms(in: directory) { return true }
        NotificationManager.shared.addNotification(.warning(needsTrustMessage))
        return false
    }
}
