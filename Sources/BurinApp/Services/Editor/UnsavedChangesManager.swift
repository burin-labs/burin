//
//  UnsavedChangesManager.swift
//  burin
//
//  Tracks open documents with unsaved changes. Provides quit-time save prompts.
//

import Foundation
import AppKit

@MainActor
final class UnsavedChangesManager: ObservableObject {
    static let shared = UnsavedChangesManager()

    /// The open documents of every window.
    var openDocuments: [String: DocumentModel] { OpenDocuments.everywhere }

    var unsavedDocuments: [(path: String, doc: DocumentModel)] {
        openDocuments.compactMap { (path, doc) in
            doc.hasUnsavedChanges ? (path, doc) : nil
        }.sorted { $0.path < $1.path }
    }

    var hasUnsavedChanges: Bool {
        openDocuments.values.contains { $0.hasUnsavedChanges }
    }

    // MARK: - Quit prompt

    /// Asks once for every window, whether it is in the Dock, on another Space
    /// or already closed. Quitting, or closing them all, stops unless the
    /// answer is carried out.
    func promptForUnsavedChanges() -> NSApplication.TerminateReply {
        // Automation has nobody to answer for a reply it quits on purpose.
        let stopsReply = !EditorAutomationSettings.isEnabled
            && ProjectWindows.shared.open.contains { $0.conversation.isProcessing }
        guard LeaveProjectQuestion.mayLeave(unsaved: unsavedDocuments.map(\.doc), stopsReply: stopsReply) else {
            return .terminateCancel
        }
        return .terminateNow
    }

    /// Saves every one it can; false if any is left.
    func saveAll(_ documents: [DocumentModel]) -> Bool {
        let failed = documents.filter { !$0.saveNow() }
        for document in failed where document.conflict == nil {
            NotificationManager.shared.addNotification(
                .error("Could not save \(document.fileName)", detail: document.lastError ?? ""))
        }
        return failed.isEmpty
    }

    /// Keeps a copy of every unsaved text, in case Burin crashes, unless the
    /// person turned that off.
    func updateCrashCopies(_ copies: CrashCopies = .shared) {
        copies.update(AutoSaveService.shared.isEnabled ? unsavedDocuments.map(\.doc) : [])
    }

    private init() {}
}
