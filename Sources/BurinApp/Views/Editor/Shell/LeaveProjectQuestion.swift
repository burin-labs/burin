import AppKit

/// Asked before a window lets go of its project: another folder replaces it,
/// the window closes, or Burin quits. Nothing unsaved goes, and no reply stops,
/// without the user saying so.
@MainActor
enum LeaveProjectQuestion {
    enum Answer { case save, discard, cancel }

    /// The three places that wait for the user. Tests replace them.
    static var ask: @MainActor (_ files: [String], _ stopsReply: Bool) -> Answer = showQuestion
    static var chooseLocation: @MainActor (DocumentModel) -> URL? = showSavePanel
    static var reportFailure: @MainActor (_ files: [String]) -> Void = showFailure

    static func mayLeave(unsaved: [DocumentModel], stopsReply: Bool) -> Bool {
        guard !unsaved.isEmpty || stopsReply else { return true }
        let files = Set(unsaved.map(\.fileName)).sorted()
        switch ask(files, stopsReply) {
        case .cancel: return false
        case .discard: return true
        case .save: return save(unsaved)
        }
    }

    /// False when a file was not written, so that its edits stay open.
    private static func save(_ documents: [DocumentModel]) -> Bool {
        let versions = Dictionary(grouping: documents, by: \.filePath)
        var failed: [String] = []
        for document in documents.sorted(by: { $0.filePath < $1.filePath }) {
            if document.isUntitledDraft {
                guard let location = chooseLocation(document) else { return false }
                document.prepareForFirstSave(at: location.path)
            } else if let others = versions[document.filePath], others.contains(where: { $0.content != document.content }) {
                // Two windows hold different edits. Writing one would lose the other.
                failed.append(document.fileName)
                continue
            }
            if !document.saveNow() { failed.append(document.fileName) }
        }
        if !failed.isEmpty { reportFailure(Set(failed).sorted()) }
        return failed.isEmpty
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
        panel.directoryURL = URL(fileURLWithPath: document.filePath).deletingLastPathComponent()
        return panel.runModal() == .OK ? panel.url : nil
    }

    private static func showFailure(_ files: [String]) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.LeaveProject.couldNotSave
        alert.informativeText = list(files)
        alert.runModal()
    }

    /// Names the files, or the first ones and how many more.
    private static func list(_ files: [String]) -> String {
        let shown = files.prefix(8).map { "  \u{2022} " + $0 }
        return (shown + (files.count > 8 ? ["  \u{2022} +\(files.count - 8)"] : [])).joined(separator: "\n")
    }
}
