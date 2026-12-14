//
//  Strings+Atlas.swift
//  BurinCompanion
//

import Foundation

extension L10n {
    enum Atlas {
        static let title = String(localized: "Atlas")
        static let rowHint = String(localized: "Shows how this project is put together")
        static let zoomOut = String(localized: "Zoom out")
        static let zoomIn = String(localized: "Zoom in")
        static let reload = String(localized: "Rebuild atlas")
        static let mappingTitle = String(localized: "Mapping this project")
        static let mappingDetail = String(localized: "Reading imports and folder summaries on your Mac.")
        static let unavailableTitle = String(localized: "No atlas yet")
        static let unavailableDetail = String(localized: "Burin Code on your Mac builds it from the project's code index.")
        static let loading = String(localized: "Loading the atlas")
        static let emptyFolderTitle = String(localized: "Nothing inside")
        static let emptyFolderDetail = String(localized: "This folder has no modules the code index could resolve.")
        static let clearSelection = String(localized: "Clear selection")
        static let sendToAgent = String(localized: "Send to agent")
        static let outdated = String(localized: "Outdated")

        /// Quick requests: the button title and the request it fills in.
        static let quickRequests: [(title: String, request: String)] = [
            (String(localized: "Explain"), String(localized: "Explain what this does and how it fits with the rest.")),
            (String(localized: "Find problems"), String(localized: "Find the riskiest problems here: tangled dependencies, dead code, missing tests.")),
            (String(localized: "Simplify"), String(localized: "Propose how to simplify this, with the blast radius of each step.")),
            (String(localized: "Plan a rework"), String(localized: "Plan a rework of this into a cleaner shape. Ask me before editing."))
        ]

        static func requestPlaceholder(_ selection: String) -> String {
            String(localized: "What should the agent do with \(selection)?")
        }
        static func pair(_ first: String, _ second: String) -> String {
            String(localized: "\(first) and \(second)")
        }
        static func parts(_ count: Int) -> String {
            String(localized: "these \(count) parts")
        }
        static func open(_ name: String) -> String {
            String(localized: "Open \(name)")
        }
        static func files(_ count: Int) -> String {
            count == 1 ? String(localized: "1 file") : String(localized: "\(count) files")
        }
    }
}
