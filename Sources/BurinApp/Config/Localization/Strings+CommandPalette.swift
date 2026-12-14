//
//  Strings+CommandPalette.swift
//  burin
//

import Foundation

extension L10n {
    enum CommandPalette {
        static let searchFilesPlaceholder = String(localized: "Search files by name...")
        static let searchCommandsPlaceholder = String(localized: "Type a command, like Load skill…")
        static let files = String(localized: "Files")
        static let actions = String(localized: "Actions")
        static let toggleMode = String(localized: "Toggle between file search and command palette")
        static let noMatchingFiles = String(localized: "No matching files")
        static let noMatchingCommands = String(localized: "No matching commands")
        static let recentBadge = String(localized: "recent")
        static let loadSkillTitle = String(localized: "Load skill")
        static let loadSkillSearchPlaceholder = String(localized: "Search skills by name or description...")
        static let noMatchingSkills = String(localized: "No matching skills")
    }
}
