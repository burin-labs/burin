//
//  HarnpackReleaseAlert.swift
//  BurinApp
//
//  NSAlert wrapper rendering the post-run Release record from a
//  successful `.harnpack` import (issue #909). The receipt JSON is
//  saved next to the project (`<project>/.burin/receipts/`) so the
//  existing `AuditTrailPanel` / `ReceiptStore` watcher picks it up —
//  the alert is just a "you can find it here" confirmation, not the
//  primary surface.
//

import AppKit
import BurinCore
import Foundation

@MainActor
enum HarnpackReleaseAlert {

    static func show(release: HarnWorkflowRunReceipt, savedTo: String?) {
        let alert = NSAlert()
        alert.alertStyle = release.status == "completed" ? .informational : .warning
        alert.messageText = String(localized: "Pack imported")
        alert.informativeText = renderBody(release: release, savedTo: savedTo)
        alert.addButton(withTitle: String(localized: "OK"))
        if savedTo != nil {
            alert.addButton(withTitle: String(localized: "Reveal receipt in Finder"))
        }
        let response = alert.runModal()
        if response == .alertSecondButtonReturn, let savedTo {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: savedTo)])
        }
    }

    static func renderBody(release: HarnWorkflowRunReceipt, savedTo: String?) -> String {
        var lines: [String] = []
        // Harn writes "completed" for every step without running any.
        lines.append(String(localized: "The steps in this pack were not run."))
        lines.append("")
        lines.append("Bundle:   \(release.bundleId) v\(release.bundleVersion)")
        lines.append("Workflow: \(release.workflowId) v\(release.workflowVersion)")
        lines.append("Digest:   \(release.graphDigest)")
        if let triggerId = release.triggerId {
            lines.append("Trigger:  \(triggerId)")
        }
        if !release.executedNodes.isEmpty {
            lines.append("")
            lines.append(String(localized: "Steps in this pack:"))
            for node in release.executedNodes {
                lines.append("  - \(node.nodeId) (\(node.kind))")
            }
        }
        if let savedTo {
            lines.append("")
            lines.append("Receipt saved to:")
            lines.append("  \(savedTo)")
        }
        return lines.joined(separator: "\n")
    }
}
