//
//  Strings+Permissions.swift
//  burin
//

import Foundation

extension L10n {
    enum Permissions {
        static let headline = String(localized: "Persistent approval rules")
        static let description = String(
            localized: """
            Rules saved here apply automatically the next time the agent asks \
            for the same tool. Remove an entry to be prompted again.
            """
        )
        static let userLayerTitle = String(localized: "User rules")
        static let workspaceLayerTitle = String(localized: "Workspace rules")
        static let noWorkspace = String(localized: "Open a workspace to see project-scoped rules.")
        static let empty = String(localized: "No remembered rules at this layer yet.")
        static let allow = String(localized: "Allow")
        static let deny = String(localized: "Deny")
        static let ask = String(localized: "Ask")
        static let matchAll = String(localized: "Matches any tool")
        static let deleteHelp = String(localized: "Forget this rule")
    }
}
