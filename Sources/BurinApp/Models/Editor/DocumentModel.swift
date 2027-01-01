//
//  DocumentModel.swift
//  burin
//
//  Manages a single document with file I/O, change tracking, external file watching,
//  and conflict resolution when the file changes on disk while the user has unsaved edits.
//

import AppKit
import BurinCore
import Foundation
import LSPClient
import Combine
import os

private let documentModelLogger = Logger(subsystem: "com.burin.code", category: "DocumentModel")

// MARK: - File Conflict

enum FileConflictResolution {
    case keepLocal       // Keep user's version, ignore disk changes
    case reloadFromDisk  // Discard local changes, load disk version
}

// MARK: - Conflict Section Model

/// Represents one conflict hunk parsed from git conflict markers.
///
/// Sides are stored as line arrays so an empty side (zero lines) stays
/// distinguishable from a side containing a single blank line; joined
/// strings collapse both to "" and can't be reassembled losslessly.
struct ConflictHunk: Identifiable {
    let id: UUID
    let oursLines: [String]
    let theirsLines: [String]
    let oursBranch: String
    let theirsBranch: String
    var resolution: ConflictResolutionChoice?

    var ours: String { oursLines.joined(separator: "\n") }
    var theirs: String { theirsLines.joined(separator: "\n") }

    init(id: UUID = UUID(), oursLines: [String], theirsLines: [String], oursBranch: String = "", theirsBranch: String = "", resolution: ConflictResolutionChoice? = nil) {
        self.id = id
        self.oursLines = oursLines
        self.theirsLines = theirsLines
        self.oursBranch = oursBranch
        self.theirsBranch = theirsBranch
        self.resolution = resolution
    }
}

/// Strategy for resolving a single conflict hunk.
enum ConflictResolutionChoice {
    case ours
    case theirs
    case both
}

/// Utility to parse and resolve git-style conflict markers.
enum GitConflictResolver {
    /// Parse content containing git conflict markers into alternating
    /// non-conflict text and conflict hunks.
    /// Returns (sections, hunks) where sections[i] is the non-conflict lines
    /// and hunks[i] is the conflict between sections[i] and sections[i+1].
    /// Marker lines are consumed; `resolve` re-inserts the line breaks they
    /// carried, so parse + resolve round-trips everything but the markers.
    static func parse(_ content: String) -> (sections: [[String]], hunks: [ConflictHunk]) {
        var sections: [[String]] = []
        var hunks: [ConflictHunk] = []
        var currentLines: [String] = []
        var oursLines: [String] = []
        var inOurs = false
        var inTheirs = false
        var currentOursBranch = ""

        for line in content.components(separatedBy: "\n") {
            if line.hasPrefix("<<<<<<<") {
                // Start of conflict: save preceding non-conflict text
                sections.append(currentLines)
                currentLines = []
                oursLines = []
                inOurs = true
                // Extract branch name after "<<<<<<< "
                let marker = line.dropFirst(7)
                currentOursBranch = marker.trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("=======") && inOurs {
                inOurs = false
                inTheirs = true
            } else if line.hasPrefix(">>>>>>>") && inTheirs {
                // Extract branch name after ">>>>>>> "
                let marker = line.dropFirst(7)
                let theirsBranch = marker.trimmingCharacters(in: .whitespaces)
                // End of conflict: capture the hunk
                hunks.append(ConflictHunk(
                    oursLines: oursLines,
                    theirsLines: currentLines,
                    oursBranch: currentOursBranch,
                    theirsBranch: theirsBranch
                ))
                currentLines = []
                inTheirs = false
                currentOursBranch = ""
            } else if inOurs {
                oursLines.append(line)
            } else if inTheirs {
                currentLines.append(line)
            } else {
                currentLines.append(line)
            }
        }
        // Trailing non-conflict text
        sections.append(currentLines)
        return (sections, hunks)
    }

    /// Resolve parsed conflict using the given choices (one per hunk).
    /// If choices is nil or short, defaults to keeping "ours" for the
    /// uncovered hunks. Assembles line-wise so the line breaks consumed by
    /// the conflict-marker lines are restored between pieces.
    static func resolve(sections: [[String]], hunks: [ConflictHunk], choices: [ConflictResolutionChoice]? = nil) -> String {
        var lines: [String] = []
        for (i, section) in sections.enumerated() {
            lines.append(contentsOf: section)
            if i < hunks.count {
                let choice = choices != nil && i < choices!.count ? choices![i] : .ours
                switch choice {
                case .ours:
                    lines.append(contentsOf: hunks[i].oursLines)
                case .theirs:
                    lines.append(contentsOf: hunks[i].theirsLines)
                case .both:
                    lines.append(contentsOf: hunks[i].oursLines)
                    lines.append(contentsOf: hunks[i].theirsLines)
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Check whether content contains git conflict markers.
    static func hasConflictMarkers(_ content: String) -> Bool {
        var text = content
        return text.withUTF8 { bytes in
            guard let base = bytes.baseAddress else { return false }
            return ["<<<<<<<", "=======", ">>>>>>>"].allSatisfy { (marker: String) in
                memmem(base, bytes.count, marker, marker.utf8.count) != nil
            }
        }
    }
}

// MARK: - Merge conflict session

@MainActor
class MergeConflictSession: ObservableObject {
    /// The text the hunks were found in.
    let content: String
    @Published var hunks: [ConflictHunk]
    @Published var sections: [[String]]
    let oursBranch: String
    let theirsBranch: String
    let filePath: String

    var unresolvedCount: Int { hunks.filter { $0.resolution == nil }.count }
    var totalCount: Int { hunks.count }
    var isFullyResolved: Bool { unresolvedCount == 0 }

    init(content: String, filePath: String) {
        self.filePath = filePath
        self.content = content
        let parsed = GitConflictResolver.parse(content)
        self.sections = parsed.sections
        self.hunks = parsed.hunks
        self.oursBranch = parsed.hunks.first?.oursBranch ?? "HEAD"
        self.theirsBranch = parsed.hunks.first?.theirsBranch ?? "incoming"
    }

    func resolveHunk(id: UUID, choice: ConflictResolutionChoice) {
        guard let index = hunks.firstIndex(where: { $0.id == id }) else { return }
        hunks[index].resolution = choice
    }

    func acceptAllCurrent() {
        for index in hunks.indices {
            hunks[index].resolution = .ours
        }
    }

    func acceptAllIncoming() {
        for index in hunks.indices {
            hunks[index].resolution = .theirs
        }
    }

    func buildResolvedContent() -> String {
        GitConflictResolver.resolve(
            sections: sections,
            hunks: hunks,
            choices: hunks.map { $0.resolution ?? .ours }
        )
    }
}

struct FileConflict: Identifiable {
    let id = UUID()
    let filePath: String
    let localContent: String
    let diskContent: String
    let timestamp: Date
}

@MainActor
class DocumentModel: ObservableObject {
    @Published var filePath: String
    /// Changed only through `change(to:basedOn:by:)`, so nobody can write over
    /// text they have not seen.
    @Published private(set) var content: String = "" {
        didSet {
            hasMergeConflictMarkers = GitConflictResolver.hasConflictMarkers(content)
            differsFromDisk = !content.isSameText(as: savedContent)
            history.record(from: oldValue, to: content, by: editor)
            textSource = editor
            contentChangedAt = Date()
            didChange.send()
        }
    }
    /// The editor `content` last came from; nil after a reload, a format or an
    /// agent's edit. Two panes can show one file.
    private(set) weak var textSource: AnyObject?
    private(set) var contentChangedAt = Date.distantPast

    /// Sent as soon as `content` has changed. Editors listen to this and do not
    /// wait to be redrawn: a covered window may not be for a long time.
    let didChange = PassthroughSubject<Void, Never>()
    /// Where the caret was when this file's editor last left the screen.
    var lastSelection: NSRange?

    /// Every change to `content`, as steps to take back.
    var undoManager: UndoManager { history.undoManager }
    private let history = DocumentHistory()
    /// Who is typing the change being made.
    private weak var editor: AnyObject?

    /// `base` is the text the writer started from. If the document has moved on
    /// since, both changes are kept. An editor names itself, so that what is
    /// typed in it makes one undo step.
    func change(to text: String, basedOn base: String, by editor: AnyObject? = nil) {
        self.editor = editor
        defer { self.editor = nil }
        content = base.isSameText(as: content) ? text : TextMerge.merge(base: base, mine: text, theirs: content)
    }

    /// Formats the saved file. Where the person typed meanwhile, their text wins.
    func format(_ run: () async throws -> String?) async rethrows {
        let saved = savedContent
        isBeingFormatted = true
        defer {
            isBeingFormatted = false
            takeDiskChange()
        }
        guard let formatted = try await run(), !formatted.isSameText(as: saved) else { return }
        let hasTyped = !content.isSameText(as: saved)
        content = hasTyped ? TextMerge.merge(base: saved, mine: formatted, theirs: content, yielding: true) : formatted
        // Most formatters write the file themselves.
        if let onDisk = try? Self.read(filePath), onDisk.isSameText(as: formatted) {
            savedContent = formatted
        } else if !hasTyped {
            _ = write(mayAsk: false)
        }
    }
    private var isBeingFormatted = false

    private(set) var hasMergeConflictMarkers = false
    var hasUnsavedChanges: Bool { isUntitledDraft || differsFromDisk }
    /// Compared once per change to either side, not on every read.
    private var differsFromDisk = false
    @Published var isUntitledDraft: Bool = false
    /// The roots of the projects it was opened in. Two windows can show one file.
    var projects: Set<String> = []
    @Published var isSaving: Bool = false
    @Published var lastError: String?

    /// Active conflict when disk content diverges from local while user has unsaved changes
    @Published var conflict: FileConflict?

    /// Sent before `content` is written out, so an open editor can check it
    /// against the text on screen.
    let willSave = PassthroughSubject<Void, Never>()

    /// Whether the file was deleted externally
    @Published var isDeletedOnDisk: Bool = false

    @Published private(set) var savedContent: String = "" {
        didSet { differsFromDisk = !content.isSameText(as: savedContent) }
    }
    private var fileWatcher: DispatchSourceFileSystemObject?
    private var fileDescriptor: Int32 = -1
    private var debounceWorkItem: DispatchWorkItem?
    /// When the events not yet looked at began.
    private var firstEvent: DispatchTime?
    private var diskReadFailed = false

    init(filePath: String) {
        self.filePath = filePath
        // Load content synchronously to avoid blank flash
        do {
            let data = try readFile()
            self.savedContent = data
            self.content = data
        } catch {
            if !Self.isMissingFileError(error) {
                self.lastError = error.localizedDescription
                documentModelLogger.error("Failed to synchronously load document \(filePath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            } else { diskReadFailed = false }
        }
        hasMergeConflictMarkers = GitConflictResolver.hasConflictMarkers(content)
        differsFromDisk = !content.isSameText(as: savedContent)
        // Opening the file is not something to undo.
        undoManager.removeAllActions()
        history.restore = { [weak self] edit in
            guard let self else { return }
            content = edit(content)
        }
        if !diskReadFailed { startWatching() }
    }

    nonisolated func cleanUp() {
        // Called when document is no longer needed
    }

    func loadFile() async {
        do {
            let data = try readFile()
            self.content = data
            self.savedContent = data
            self.isUntitledDraft = false
            self.isDeletedOnDisk = false
            self.conflict = nil
        } catch {
            self.lastError = "Failed to load file: \(error.localizedDescription)"
        }
    }

    /// Changes the text as one step. It is saved too if it had no unsaved edits
    /// and its file is as the document last read it.
    func change(_ edit: (String) throws -> String) rethrows -> ProjectFileEditor.Outcome {
        willSave.send()
        let after = try edit(content)
        guard !after.isSameText(as: content) else { return .unchanged }
        let hadUnsavedChanges = hasUnsavedChanges
        content = after
        guard !hadUnsavedChanges, !diskReadFailed else { return .leftUnsaved }
        readDiskChange()
        guard conflict == nil, !isDeletedOnDisk, write(mayAsk: false) else { return .leftUnsaved }
        return .saved
    }

    @discardableResult
    func save() async -> Bool { write() }

    /// For quitting, which cannot wait.
    func saveNow() -> Bool { write() }

    /// Never writes over a change to the file that nobody here has seen.
    private func write(mayAsk: Bool = true) -> Bool {
        willSave.send()
        // A draft's place was chosen, and any overwrite agreed to, in the save panel.
        if !isUntitledDraft, FileManager.default.fileExists(atPath: filePath) {
            takeDiskChange()
            guard !diskReadFailed else {
                lastError = "The file on disk could not be read, so it was not saved over. Your editor changes are kept."
                return false
            }
        }
        guard conflict == nil else {
            NotificationManager.shared.addNotification(
                .warning("\(fileName) was not saved: choose which version to keep first")
            )
            return false
        }
        isSaving = true
        defer { isSaving = false }

        do {
            do {
                try ProjectFile.write(content, to: filePath, by: .person(replacingReadOnly: replacesReadOnly))
            } catch ProjectFile.Failure.readOnly where mayAsk && Self.mayReplaceReadOnly(fileName) {
                replacesReadOnly = true
                try ProjectFile.write(content, to: filePath, by: .person(replacingReadOnly: true))
            }
            savedContent = content
            isUntitledDraft = false
            isDeletedOnDisk = false
            diskReadFailed = false
            // Saving puts a new file in the old one's place.
            startWatching()
            return true
        } catch {
            self.lastError = "Failed to save file: \(error.localizedDescription)"
            return false
        }
    }

    /// Asked once for a file, not at every save of it.
    private var replacesReadOnly = false
    static var mayReplaceReadOnly: (_ fileName: String) -> Bool = { fileName in
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.Editor.readOnlyTitle(fileName)
        alert.informativeText = L10n.Editor.readOnlyDetail
        alert.addButton(withTitle: L10n.Editor.overwrite)
        alert.addButton(withTitle: L10n.Common.cancel)
        return alert.runModal() == .alertFirstButtonReturn
    }

    var fileName: String {
        URL(fileURLWithPath: filePath).lastPathComponent
    }

    func markAsUnsavedDraft() {
        isUntitledDraft = true
    }

    func prepareForFirstSave(at newPath: String) {
        guard filePath != newPath else { return }
        stopWatching()
        filePath = newPath
        if isDeletedOnDisk { isDeletedOnDisk = false }
        lastError = nil
        diskReadFailed = false
    }

    private func readFile() throws -> String {
        diskReadFailed = true
        let content = try Self.read(filePath)
        diskReadFailed = false
        return content
    }

    private static func read(_ filePath: String) throws -> String {
        let limit = 16 * 1024 * 1024
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: filePath))
        defer { try? handle.close() }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else {
            throw CocoaError(.fileReadTooLarge, userInfo: [NSLocalizedDescriptionKey: "Burin can edit files up to 16 MB. This file was not opened."])
        }
        guard let content = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return content
    }

    private static func isMissingFileError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == NSCocoaErrorDomain && [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(nsError.code)
    }

    // MARK: - Conflict Resolution

    func resolveConflict(_ resolution: FileConflictResolution) {
        guard let conflict = conflict else { return }
        savedContent = conflict.diskContent

        switch resolution {
        case .keepLocal:
            NotificationManager.shared.addNotification(
                .info("Kept local changes for \(fileName)")
            )

        case .reloadFromDisk:
            content = conflict.diskContent
            NotificationManager.shared.addNotification(
                .info("Reloaded \(fileName) from disk")
            )
        }
        self.conflict = nil
    }

    // MARK: - File Watching (for external changes)

    private func startWatching() {
        stopWatching()

        fileDescriptor = open(filePath, O_EVTONLY)
        if fileDescriptor < 0, isDeletedOnDisk {
            // It may come back, as when a branch is switched twice. Its folder
            // can be gone too.
            var folder = URL(fileURLWithPath: filePath).deletingLastPathComponent()
            fileDescriptor = open(folder.path, O_EVTONLY)
            while fileDescriptor < 0, folder.path != "/" {
                folder.deleteLastPathComponent()
                fileDescriptor = open(folder.path, O_EVTONLY)
            }
        }
        guard fileDescriptor >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fileDescriptor,
            eventMask: [.write, .rename, .delete],
            queue: .main
        )

        source.setEventHandler { [weak self] in
            guard let self = self else { return }
            // One look for a burst of events, as when a file is saved and then
            // renamed. A busy folder may never be quiet, so not too late either.
            self.debounceWorkItem?.cancel()
            let now = DispatchTime.now(), first = self.firstEvent ?? now
            self.firstEvent = first
            let work = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.firstEvent = nil
                Task { @MainActor in
                    await self.handleExternalChange()
                }
            }
            self.debounceWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: min(now + 0.15, first + 1), execute: work)
        }

        source.setCancelHandler { [fd = fileDescriptor] in
            close(fd)
        }

        source.resume()
        fileWatcher = source
    }

    func stopWatching() {
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        firstEvent = nil
        fileWatcher?.cancel()
        fileWatcher = nil
        fileDescriptor = -1
    }

    private func handleExternalChange() async {
        guard fileWatcher != nil else { return }
        // Whoever changed the file may have put a new one in its place.
        startWatching()
        // Our own saves need no exception: the text is the one last saved.
        readDiskChange()
        guard isDeletedOnDisk else { return }
        startWatching()
        // It can have come back before the folder was being watched.
        if FileManager.default.fileExists(atPath: filePath) {
            startWatching()
            readDiskChange()
        }
    }

    /// Takes in a change made to the file by something else. Unsaved edits are
    /// never replaced: changes to other lines are merged, and changes to the
    /// same ones become a conflict for the person to settle.
    func readDiskChange() {
        if !isBeingFormatted { takeDiskChange() }
    }

    private func takeDiskChange() {
        // Check if file was deleted
        guard FileManager.default.fileExists(atPath: filePath) else {
            guard !isDeletedOnDisk else { return }
            isDeletedOnDisk = true
            NotificationManager.shared.addNotification(
                .warning("\(fileName) was deleted on disk")
            )
            return
        }

        if isDeletedOnDisk { isDeletedOnDisk = false }

        // Read the new content from disk
        let newData: String
        do {
            newData = try readFile()
        } catch {
            documentModelLogger.error("Failed to read external change for \(self.filePath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return
        }

        if newData.isSameText(as: savedContent) {
            // What the conflict was about is gone from the file again.
            if conflict != nil { conflict = nil }
            return
        }
        if let conflict, newData.isSameText(as: conflict.diskContent) { return }

        if content.isSameText(as: newData) {
            savedContent = newData
            conflict = nil
        } else if conflict == nil, let merged = TextMerge.mergeIfApart(base: savedContent, mine: content, theirs: newData) {
            content = merged
            savedContent = newData
        } else if hasUnsavedChanges {
            // User has local edits AND file changed on disk — conflict!
            conflict = FileConflict(
                filePath: filePath,
                localContent: content,
                diskContent: newData,
                timestamp: Date()
            )
            NotificationManager.shared.addNotification(
                .warning("Conflict: \(fileName) changed on disk while you have unsaved edits")
            )
        } else {
            // No local edits — reload cleanly
            content = newData
            savedContent = newData
        }
    }
}
