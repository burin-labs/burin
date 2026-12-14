//
//  Strings+ReportProblem.swift
//  burin
//

import Foundation

extension L10n {
    /// "Report a problem": the sheet, its result notices, and the menu item.
    enum ReportProblem {
        static let menuItem = String(localized: "Report a Problem\u{2026}")
        static let title = String(localized: "Report a problem")
        static let intro = String(localized: "Tell us what went wrong. Burin saves the report as a file on this Mac for you to attach to a GitHub issue.")
        static let messageLabel = String(localized: "What happened?")
        static let messagePlaceholder = String(localized: "Describe the problem and what you expected instead.")
        static func includeTranscript(_ size: String) -> String {
            String(localized: "Include this conversation's transcript (\(size))")
        }
        static let noTranscript = String(localized: "This conversation has no transcript yet.")
        static let showTranscript = String(localized: "Show the exact text that will be attached")
        static let transcriptRedactedNote = String(localized: "Recognized keys and tokens are replaced with [redacted].")
        static let includeScreenshot = String(localized: "Include a screenshot of this window")
        static let noScreenshot = String(localized: "Burin could not capture this window.")
        static let screenshotThumbnail = String(localized: "The screenshot that will be attached")
        static let summaryHeading = String(localized: "What the report contains")
        static let summaryAppVersion = String(localized: "App version")
        static let summaryOS = String(localized: "macOS version")
        static let summarySurface = String(localized: "Source")
        static let summarySurfaceValue = String(localized: "Burin IDE")
        static let summarySession = String(localized: "Session")
        static let summaryAttachments = String(localized: "Attachments")
        static let none = String(localized: "None")
        static let save = String(localized: "Save")
        static let saved = String(localized: "Saved the problem report. Attach the file to a GitHub issue.")
    }
}
