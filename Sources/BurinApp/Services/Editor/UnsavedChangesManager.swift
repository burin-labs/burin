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

    /// Shows a modal alert listing unsaved files. Returns the user's choice.
    func promptForUnsavedChanges() -> NSApplication.TerminateReply {
        let unsaved = unsavedDocuments
        guard !unsaved.isEmpty else { return .terminateNow }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "You have unsaved changes")

        let fileList = unsaved.map { "  • " + URL(fileURLWithPath: $0.path).lastPathComponent }
            .joined(separator: "\n")
        alert.informativeText = String(localized: "The following files have unsaved changes:\n\n\(fileList)\n\nDo you want to save them before quitting?")

        alert.addButton(withTitle: String(localized: "Save All & Quit"))
        alert.addButton(withTitle: String(localized: "Discard & Quit"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        let response = alert.runModal()

        switch response {
        case .alertFirstButtonReturn:
            // One that could not be saved, or that changed on disk, keeps the app open.
            guard saveAll(unsaved.map(\.doc)) else { return .terminateCancel }
            return .terminateNow

        case .alertSecondButtonReturn:
            return .terminateNow

        case .alertThirdButtonReturn:
            // Cancel
            return .terminateCancel

        default:
            return .terminateCancel
        }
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
