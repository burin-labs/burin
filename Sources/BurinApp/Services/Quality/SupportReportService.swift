//
//  SupportReportService.swift
//  burin
//
//  The IDE's projection of "Report a problem". BurinCore's `SupportReport`
//  owns the report shape and the file it writes; this service supplies the
//  app's facts, saves the report, and shows the person where it is so they
//  can attach it to a GitHub issue.
//

import AppKit
import Foundation
import BurinCore

@MainActor
enum SupportReportService {
    static var hostFacts: SupportReportHostFacts {
        let info = Bundle.main.infoDictionary
        return SupportReportHostFacts(
            surface: "ide",
            appVersion: info?["CFBundleShortVersionString"] as? String ?? "unknown",
            build: info?["CFBundleVersion"] as? String,
            os: SupportReportHostFacts.currentOperatingSystem()
        )
    }

    /// Writes the report, reveals it in Finder, and says where it is. Throws
    /// when the report is refused or cannot be written.
    static func save(_ draft: SupportReportDraft) throws {
        let url = try SupportReport.write(draft, host: hostFacts)
        NotificationManager.shared.addNotification(.success(L10n.ReportProblem.saved, detail: url.path))
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
