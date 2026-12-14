//
//  Strings+Sidebar.swift
//  BurinCompanion
//

import Foundation

extension L10n {
    enum Sidebar {
        static let sketches = String(localized: "Notebooks")
        static let newSketch = String(localized: "New notebook")
        static let renameSketch = String(localized: "Rename notebook")
        static let namePlaceholder = String(localized: "Name")
        static let noProject = String(localized: "No project open")
        static let openOnMac = String(localized: "Open on your Mac")
        static let prototypes = String(localized: "Prototypes")
        static let building = String(localized: "Building…")

        static func openProjects(_ count: Int) -> String {
            String(localized: "\(count) open on your Mac")
        }
        static func projectWorking(_ name: String) -> String {
            String(localized: "\(name) · working")
        }
        static func defaultSketchTitle(_ number: Int) -> String {
            String(localized: "Notebook \(number)")
        }
    }

    /// Where a sketch stands with the agent.
    enum SketchStatus {
        static let empty = String(localized: "Empty")
        static let draft = String(localized: "Not sent")
        static let changed = String(localized: "Changed since sent")
        static let queued = String(localized: "Queued")
        static let sent = String(localized: "Sent")
        static let working = String(localized: "Agent is working")
    }
}
