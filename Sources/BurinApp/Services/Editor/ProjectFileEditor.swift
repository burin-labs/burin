import Foundation
import LSPClient

/// Changes files across the project: rename, code actions, codemods, replace in
/// project and multi-file editing all come through here.
///
/// A file open in a tab is changed through its document, so its unsaved edits
/// survive and the change can be undone. Only closed files are written directly.
@MainActor
enum ProjectFileEditor {
    enum Outcome {
        case unchanged
        case saved
        /// The tab had unsaved edits, or its file has changed on disk.
        case leftUnsaved
    }

    enum Failure: LocalizedError {
        case changedMeanwhile
        case changedSinceRequest

        var errorDescription: String? {
            switch self {
            case .changedMeanwhile: String(localized: "The file changed while saving.")
            case .changedSinceRequest: String(localized: "The file changed after the language server read it.")
            }
        }
    }

    /// What a person would see: the open tab's text, or the file's.
    static func text(of path: String) throws -> String {
        try openDocument(path)?.content ?? String(contentsOfFile: path, encoding: .utf8)
    }

    @discardableResult
    static func change(_ path: String, _ edit: (String) throws -> String) throws -> Outcome {
        if let document = openDocument(path) { return try document.change(edit) }
        let before = try String(contentsOfFile: path, encoding: .utf8)
        let after = try edit(before)
        guard !after.isSameText(as: before) else { return .unchanged }
        guard try String(contentsOfFile: path, encoding: .utf8).isSameText(as: before) else { throw Failure.changedMeanwhile }
        try after.write(toFile: path, atomically: true, encoding: .utf8)
        return .saved
    }

    /// Changes every file it can, and names the ones it could not.
    static func apply(_ edit: LSPWorkspaceEdit) {
        var failures: [String: Error] = [:]
        for (uri, textEdits) in edit.changes {
            let path = LSPFileURI.filePath(from: uri)
            do {
                if let requestedAt = edit.requestedAt, try changeDate(of: path) > requestedAt {
                    throw Failure.changedSinceRequest
                }
                try change(path) { LSPWorkspaceEditApplier.apply(textEdits, to: $0) }
            } catch {
                failures[path] = error
            }
        }
        warn(about: failures)
    }

    /// Names the files that could not be changed, and why.
    static func warn(about failures: [String: Error]) {
        guard !failures.isEmpty else { return }
        let files = failures.map { "\(URL(fileURLWithPath: $0.key).lastPathComponent): \($0.value.localizedDescription)" }
        NotificationManager.shared.addNotification(
            .warning(String(localized: "Some files were not changed. \(files.sorted().joined(separator: " "))"))
        )
    }

    private static func changeDate(of path: String) throws -> Date {
        if let document = openDocument(path) { return document.contentChangedAt }
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        return try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast
    }

    private static func openDocument(_ path: String) -> DocumentModel? {
        let documents = UnsavedChangesManager.shared.openDocuments
        if let document = documents[path] { return document }
        // Servers report resolved paths.
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return documents.first { URL(fileURLWithPath: $0.key).resolvingSymlinksInPath().path == resolved }?.value
    }
}
