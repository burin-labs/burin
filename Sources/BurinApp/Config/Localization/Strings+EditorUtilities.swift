//
//  Strings+EditorUtilities.swift
//  burin
//

import Foundation

extension L10n {
    enum EditorUtilities {
        static let detected = String(localized: "Detected")
        static let plainText = String(localized: "Plain Text")
        static let resetToAutoDetect = String(localized: "Reset to Auto-Detect")
        static let mergeConflictsDetected = String(localized: "Merge conflicts detected")
        static let fileChangedOnDisk = String(localized: "File changed on disk")
        static let keepMine = String(localized: "Keep Mine")
        static let reloadFromDisk = String(localized: "Reload from Disk")
        static let showDiff = String(localized: "Show Diff")
        static func mergeConflictSummary(count: Int, fileName: String) -> String {
            String(localized: "Conflicts in \(fileName): \(count). Resolve them in the merge editor below.")
        }
        static func externalChangeSummary(_ fileName: String) -> String {
            String(localized: "\(fileName) was modified externally while you have unsaved changes.")
        }
    }
}
