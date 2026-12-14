//
//  Strings.swift
//  BurinCompanion
//
//  Centralized user-facing strings, organized for future localization.
//  Uses String(localized:) so Xcode can extract these into .xcstrings catalogs.
//  Text the Mac sends (notices, transcript entries, rejection details) arrives
//  already worded and is not listed here.
//

import Foundation

enum L10n {
    enum Common {
        static let cancel = String(localized: "Cancel")
        static let done = String(localized: "Done")
        static let undo = String(localized: "Undo")
        static let redo = String(localized: "Redo")
        static let rename = String(localized: "Rename")
        static let delete = String(localized: "Delete")
        static let sendWhenAgentFinishes = String(localized: "Send when agent finishes")
    }

}
