//
//  Strings+NavigationChrome.swift
//  burin
//

import Foundation

extension L10n {
    enum CommandPaletteExt {
        static let switchToFiles = String(localized: "Switch to file search")
        static let switchToActions = String(localized: "Switch to action search")
        static let currentModeFiles = String(localized: "Current mode: files")
        static let currentModeActions = String(localized: "Current mode: actions")
        static let openFileHint = String(localized: "Open this file in the editor")
        static let runActionHint = String(localized: "Execute this command palette action")
        static func openFile(_ name: String) -> String { String(localized: "Open file \(name)") }
        static func runAction(_ name: String) -> String { String(localized: "Run action \(name)") }
        static func openFileFrom(_ directory: String) -> String { String(localized: "Open this file from \(directory)") }
        static let recentFileBadge = String(localized: "Recently opened")
    }

    enum BreadcrumbsExt {
        static let filterSiblings = String(localized: "Filter sibling paths")
        static func segment(_ label: String) -> String { String(localized: "Breadcrumb segment \(label)") }
        static let scopeHint = String(localized: "Navigate to this code scope")
        static let siblingHint = String(localized: "Open sibling navigation for this path segment")
        static let currentSelection = String(localized: "Current breadcrumb selection")
        static let openSibling = String(localized: "Open this sibling path")
    }

    enum OutlineExt {
        static let title = String(localized: "OUTLINE")
        static let collapse = String(localized: "Collapse outline")
        static let expand = String(localized: "Expand outline")
        static let toggleHint = String(localized: "Show or hide the document symbol outline")
        static let collapseSymbol = String(localized: "Collapse symbol")
        static let expandSymbol = String(localized: "Expand symbol")
        static let expandedState = String(localized: "Expanded")
        static let collapsedState = String(localized: "Collapsed")
        static func jumpToSymbol(_ name: String) -> String { String(localized: "Jump to symbol \(name)") }
    }
}
