//
//  AccessibilityAnnouncementCenter.swift
//  BurinApp
//
//  Coalesced VoiceOver announcements for dynamic agent UI updates.
//

import AppKit
import Foundation

@MainActor
enum BurinAccessibilityAnnouncementCenter {
    static func announce(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let element: Any = NSApplication.shared.keyWindow ?? NSApplication.shared
        NSAccessibility.post(
            element: element,
            notification: .announcementRequested,
            userInfo: [
                .announcement: trimmed,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ]
        )
    }
}

struct TranscriptAccessibilitySnapshot: Equatable {
    let textEntryCount: Int
    let textLength: Int
    let activitySignature: [String]
    let isProcessing: Bool
}

enum TranscriptAccessibilityAnnouncements {
    static let turnCompletedMessage = String(localized: "Agent response complete.")

    static func message(
        from previous: TranscriptAccessibilitySnapshot,
        to current: TranscriptAccessibilitySnapshot
    ) -> String? {
        if !previous.isProcessing && current.isProcessing {
            return "Agent started responding."
        }
        if previous.isProcessing
            && (current.textEntryCount > previous.textEntryCount
                || current.textLength > previous.textLength) {
            return "Agent added transcript output."
        }
        if previous.isProcessing && current.activitySignature != previous.activitySignature {
            return "Agent updated tool activity."
        }
        return nil
    }
}
