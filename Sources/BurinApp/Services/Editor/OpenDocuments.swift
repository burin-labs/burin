import Combine
import Foundation
import Observation

/// The documents open in one window, by path.
///
/// Views hold this object, never a copy of its contents, so a closed document
/// is freed. A view that reads a path in its body redraws only when that path
/// is opened or closed.
///
/// A file open in two windows is one document, and `document(at:)` finds it
/// from anywhere.
@MainActor
final class OpenDocuments {
    @Observable
    final class Entry {
        fileprivate(set) var document: DocumentModel?
    }

    struct OpenError: Error {
        let fileName: String
        let reason: String
    }

    /// Everything open in this window. Reading it does not make a view follow it.
    private(set) var all: [String: DocumentModel] = [:]
    /// Sent after a document is opened, closed or renamed, or the window closed.
    let changes = PassthroughSubject<Void, Never>()
    /// Sent at once when a file shown here gets another path.
    let renames = PassthroughSubject<(from: String, to: String), Never>()

    /// False once the window has closed. App-wide handlers may keep this object
    /// longer, but only its unsaved edits still count as open.
    var isInWindow = true {
        didSet {
            guard isInWindow != oldValue else { return }
            Self.record(self)
            changes.send()
            guard !isInWindow else { return }
            for document in all.values where !Self.isInSomeWindow(document) { document.syntax.freeTree() }
        }
    }

    /// One per path a view has asked about.
    private var entries: [String: Entry] = [:]
    private let id = UUID()

    init() {}

    subscript(path: String) -> DocumentModel? {
        if let entry = entries[path] { return entry.document }
        let entry = Entry()
        entry.document = all[path]
        entries[path] = entry
        return entry.document
    }

    /// The document for a file, read from disk unless some window has it open.
    @discardableResult
    func open(_ path: String) throws(OpenError) -> DocumentModel {
        if let document = all[path] { return document }
        let document: DocumentModel
        if let shared = Self.document(at: path) {
            document = shared
        } else {
            document = DocumentModel(filePath: path)
            if let reason = document.lastError { throw OpenError(fileName: document.fileName, reason: reason) }
        }
        set(document, at: path)
        return document
    }

    func close(_ path: String) {
        guard let document = all[path] else { return }
        set(nil, at: path)
        if !Self.isOpen(document) { document.stopWatching() }
    }

    func closeAll() {
        for path in all.keys { close(path) }
    }

    /// Gives a file its new path in every window that shows it. It takes the
    /// place of a file already open there, which it was saved over.
    static func rename(_ path: String, to newPath: String) {
        guard path != newPath, let document = everywhere[path] else { return }
        let replaced = everywhere[newPath]
        for (id, window) in windows {
            if let owner = window.owner {
                owner.show(document, renamedFrom: path, to: newPath)
            } else if window.documents[path] === document {
                windows[id]?.documents[path] = nil
                windows[id]?.documents[newPath] = document
            }
        }
        if let replaced, !isOpen(replaced) { replaced.stopWatching() }
    }

    private func show(_ document: DocumentModel, renamedFrom path: String, to newPath: String) {
        let isShown = all[path] === document
        guard isShown || all[newPath] != nil else { return }
        if isShown { set(nil, at: path) }
        set(document, at: newPath)
        if isShown { renames.send((path, newPath)) }
    }

    private func set(_ document: DocumentModel?, at path: String) {
        all[path] = document
        entries[path]?.document = document
        Self.record(self)
        AutoSaveService.shared.documentsChanged()
        changes.send()
    }

    // MARK: - Every window

    private struct Window {
        weak var owner: OpenDocuments?
        var documents: [String: DocumentModel]
    }

    private static var windows: [UUID: Window] = [:]

    private static func record(_ owner: OpenDocuments) {
        windows[owner.id] = Window(owner: owner.isInWindow ? owner : nil, documents: owner.all)
        guard owner.isInWindow else { return }
        // Unsaved edits left by a closed window belong to the window that opens the file again.
        for (id, window) in windows where window.owner == nil {
            windows[id]?.documents = window.documents.filter { path, _ in owner.all[path] == nil }
        }
    }

    /// Documents open in any window, and those a closed window left with unsaved
    /// edits, which quitting still has to ask about.
    static var everywhere: [String: DocumentModel] {
        for (id, window) in windows where window.owner == nil {
            let unsaved = window.documents.filter { $0.value.hasUnsavedChanges }
            windows[id] = unsaved.isEmpty ? nil : Window(owner: nil, documents: unsaved)
        }
        return windows.values.reduce(into: [:]) { $0.merge($1.documents) { first, _ in first } }
    }

    /// The unsaved documents no other window shows, which go when this one lets go of them.
    var unsavedOnlyHere: [DocumentModel] {
        let others = Self.windows.filter { $0.key != id }.values.flatMap(\.documents.values)
        return all.values.filter { document in document.hasUnsavedChanges && !others.contains { $0 === document } }
    }

    /// Also matches the resolved path, which is what language servers report.
    static func document(at path: String) -> DocumentModel? {
        let documents = everywhere
        if let document = documents[path] { return document }
        let resolved = resolve(path)
        return documents.first { resolve($0.key) == resolved }?.value
    }

    private static func isOpen(_ document: DocumentModel) -> Bool {
        everywhere.values.contains { $0 === document }
    }

    private static func isInSomeWindow(_ document: DocumentModel) -> Bool {
        windows.values.contains { $0.owner != nil && $0.documents.values.contains { $0 === document } }
    }

    private static func resolve(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }
}
