//
//  Strings+ProjectLanding.swift
//  burin
//

import Foundation

extension L10n {
    enum ProjectLanding {
        static func title(_ projectName: String) -> String {
            String(localized: "Welcome to \(projectName)")
        }

        static func version(_ version: String) -> String {
            String(localized: "Burin Code \(version)")
        }

        static let opening = String(localized: "Opening your project…")
        static let suggestedFiles = String(localized: "Suggested files to start with")
        static let suggestedFilesHint = String(localized: "Picked from smaller readable files so your first glance is useful.")
        static let noSuggestions = String(localized: "Open a file from the sidebar or use Quick Open to jump anywhere in the repo.")
        static let quickOpenHint = String(localized: "\u{2318}P to quick open")
    }
}
