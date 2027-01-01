import AppKit

/// Asked before a window lets go of its project: another folder replaces it,
/// the window closes, or Burin quits. Nothing unsaved goes, and no reply stops,
/// without the user saying so.
@MainActor
enum LeaveProjectQuestion {
    enum Answer { case save, discard, cancel }

    /// The two places that wait for the user. Tests replace them.
    static var ask: @MainActor (_ files: [String], _ stopsReply: Bool) -> Answer = showQuestion
    static var chooseLocation: @MainActor (DocumentModel) -> URL? = showSavePanel

    static func mayLeave(unsaved: [DocumentModel], stopsReply: Bool) -> Bool {
        guard !unsaved.isEmpty || stopsReply else { return true }
        let files = names(of: unsaved)
        switch ask(files, stopsReply) {
        case .cancel: return false
        case .discard: return true
        case .save: return save(unsaved)
        }
    }

    /// False when a file was not written, so that its edits stay open.
    private static func save(_ documents: [DocumentModel]) -> Bool {
        let manager = UnsavedChangesManager.shared
        guard manager.saveAll(documents.filter { !$0.isUntitledDraft }) else { return false }
        for draft in documents where draft.isUntitledDraft {
            guard let location = chooseLocation(draft) else { return false }
            let untitled = draft.filePath
            draft.prepareForFirstSave(at: location.path)
            guard manager.saveAll([draft]) else {
                draft.prepareForFirstSave(at: untitled)
                return false
            }
            OpenDocuments.rename(untitled, to: location.path)
        }
        return true
    }

    /// Each file's name, with as many folders as tell it from the others.
    private static func names(of documents: [DocumentModel]) -> [String] {
        let paths = Set(documents.map(\.filePath)).map { $0.split(separator: "/") }
        return paths.map { path in
            let others = paths.filter { $0 != path }
            let length = (1...max(path.count, 1)).first { length in
                !others.contains { $0.suffix(length) == path.suffix(length) }
            }
            return path.suffix(length ?? path.count).joined(separator: "/")
        }.sorted()
    }

    private static func showQuestion(_ files: [String], stopsReply: Bool) -> Answer {
        let alert = makeAlert(files, stopsReply: stopsReply)
        switch alert.runModal() {
        case .alertFirstButtonReturn: return files.isEmpty ? .discard : .save
        case .alertThirdButtonReturn: return .discard
        default: return .cancel
        }
    }

    static func makeAlert(_ files: [String], stopsReply: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        guard !files.isEmpty else {
            alert.messageText = L10n.LeaveProject.stillWorking
            alert.informativeText = L10n.LeaveProject.stopsReply
            alert.addButton(withTitle: L10n.LeaveProject.stopReply)
            alert.addButton(withTitle: L10n.Dialog.cancel)
            return alert
        }
        let isOne = files.count == 1
        alert.messageText = isOne ? L10n.Dialog.saveChangesQuestion(files[0]) : L10n.LeaveProject.unsavedChanges
        alert.informativeText = [
            isOne ? nil : list(files), L10n.LeaveProject.changesWillBeLost, stopsReply ? L10n.LeaveProject.stopsReply : nil
        ].compactMap { $0 }.joined(separator: "\n\n")
        alert.addButton(withTitle: isOne ? L10n.Dialog.save : L10n.LeaveProject.saveAll)
        alert.addButton(withTitle: L10n.Dialog.cancel)
        alert.addButton(withTitle: L10n.Dialog.dontSave).hasDestructiveAction = true
        return alert
    }

    private static func showSavePanel(_ document: DocumentModel) -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = document.fileName
        panel.directoryURL = startFolder(for: document.filePath)
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// Without a project an untitled file is in the temporary folder, which
    /// macOS empties. Nil lets macOS choose: Documents, or the one used last.
    static func startFolder(for untitled: String) -> URL? {
        let folder = URL(fileURLWithPath: untitled).deletingLastPathComponent()
        let temporary = FileManager.default.temporaryDirectory
        return folder.resolvingSymlinksInPath().path == temporary.resolvingSymlinksInPath().path ? nil : folder
    }

    /// Names the files, or the first ones and how many more.
    private static func list(_ files: [String]) -> String {
        let shown = files.prefix(8).map { "  \u{2022} " + $0 }
        return (shown + (files.count > 8 ? ["  \u{2022} +\(files.count - 8)"] : [])).joined(separator: "\n")
    }
}
