//
//  CrashCopies.swift
//  burin
//
//  Copies of unsaved text, so that a crash loses none. They are offered when
//  a project they were open in is next opened. A copy goes away only when its text is safe
//  elsewhere or the person discards it.
//
//  All are kept in Burin's own folder. In the project they could end up in a
//  commit, and a downloaded folder could bring copies of its own.
//

import AppKit
import BurinCore
import Combine
import CryptoKit
import os

private let crashCopiesLog = Logger(subsystem: "com.burin.code", category: "CrashCopies")

/// Reading and writing happen on one queue, in the order asked for: a large
/// file takes too long to encode while a tab switches.
final class CrashCopies: @unchecked Sendable {
    static let shared = CrashCopies(folder: URL(fileURLWithPath: BurinPlatformPaths.burinFile("recovery/unsaved")))

    private struct Copy: Codable {
        var path: String
        /// One spelling for each folder, whatever links lead to it.
        var projects: Set<String>
        var isDraft: Bool
        var writtenAt: Date
        /// What the file held when the edits were made, as a digest.
        var savedText: String
        /// The run of Burin that wrote it.
        var session: UUID
        var process: Int32
        var text: String
    }

    /// A document's text, taken on the main thread.
    private struct Unsaved: Sendable {
        let path: String
        let projects: Set<String>
        let isDraft: Bool
        let text: String
        let savedText: String
    }

    /// The copies a person has just answered for, in any window.
    let answered = PassthroughSubject<Set<URL>, Never>()

    private let session = UUID()
    private let folder: URL
    private let queue = DispatchQueue(label: "burin.crash-copies", qos: .utility)
    /// What this run has written. Only used on `queue`.
    private var written: [URL: Unsaved] = [:]

    init(folder: URL) {
        self.folder = folder
    }

    /// Makes this run's copies match `unsaved`. New ones are written before old
    /// ones go, and those of an earlier run are left for the person to settle.
    @MainActor
    func update(_ unsaved: [DocumentModel]) {
        let unsaved = unsaved.filter { !$0.isUntitledDraft || !$0.content.isEmpty }.map {
            Unsaved(path: $0.filePath, projects: $0.projects, isDraft: $0.isUntitledDraft, text: $0.content, savedText: $0.savedContent)
        }
        queue.async { self.write(unsaved) }
    }

    /// Waits until everything asked for so far is on disk.
    func finish() {
        queue.sync {}
    }

    /// What earlier runs left for a project, oldest first for each file.
    func left(in project: String) async -> [RecoverableFile] {
        await withCheckedContinuation { done in
            queue.async { done.resume(returning: self.read(for: project)) }
        }
    }

    /// The person wants none of `files`.
    @MainActor
    func discard(_ files: [RecoverableFile]) {
        answered.send(Set(files.map(\.copy)))
        queue.async { files.forEach { self.remove($0.copy) } }
    }

    /// The person has restored some of `offered`. Those copies go once this run
    /// has the same text on disk, and the others are offered again next time.
    @MainActor
    func restored(_ files: [RecoverableFile], of offered: [RecoverableFile]) {
        answered.send(Set(offered.map(\.copy)))
        queue.async {
            for file in files where self.written.contains(where: {
                $0.value.text.isSameText(as: file.cachedContent) && FileManager.default.fileExists(atPath: $0.key.path)
            }) { self.remove(file.copy) }
        }
    }

    // MARK: - On the queue

    private func write(_ unsaved: [Unsaved]) {
        var kept: Set<URL> = []
        for text in unsaved {
            // Another window can hold the same edits.
            if kept.contains(where: { written[$0]?.path == text.path && written[$0]?.text.isSameText(as: text.text) == true }) { continue }
            if let url = write(text, besides: kept) {
                kept.insert(url)
            } else {
                // An older copy is better than none.
                kept.formUnion(written.filter { $0.value.path == text.path }.keys)
            }
        }
        for url in written.keys where !kept.contains(url) { remove(url) }
    }

    private func write(_ unsaved: Unsaved, besides taken: Set<URL>) -> URL? {
        // A path can be longer than a file name may be.
        var name = "\(Self.digest(unsaved.path).prefix(24))-\(session.uuidString)"
        // Two windows can hold different edits to one file.
        while taken.contains(where: { $0.lastPathComponent == name + ".burin-unsaved" }) { name += "-2" }
        let url = folder.appendingPathComponent(name + ".burin-unsaved")
        if let last = written[url], last.text.isSameText(as: unsaved.text), last.projects == unsaved.projects,
           FileManager.default.fileExists(atPath: url.path) { return url }

        let copy = Copy(
            path: unsaved.path, projects: Set(unsaved.projects.map(Self.key)), isDraft: unsaved.isDraft, writtenAt: Date(),
            savedText: Self.digest(unsaved.savedText), session: session,
            process: ProcessInfo.processInfo.processIdentifier, text: unsaved.text
        )
        do {
            // Unsaved text can be private. Nobody else may read it.
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            let new = url.appendingPathExtension("new")
            guard FileManager.default.createFile(atPath: new.path, contents: try JSONEncoder().encode(copy), attributes: [.posixPermissions: 0o600]),
                  rename(new.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            written[url] = unsaved
            return url
        } catch {
            crashCopiesLog.error("Failed to write a copy: \(error.localizedDescription)")
            return nil
        }
    }

    private func read(for project: String) -> [RecoverableFile] {
        let key = Self.key(project)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "burin-unsaved" }.compactMap { url -> RecoverableFile? in
            let copy: Copy
            do {
                copy = try JSONDecoder().decode(Copy.self, from: Data(contentsOf: url))
            } catch {
                crashCopiesLog.error("Failed to read \(url.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
                return nil
            }
            guard copy.projects.isEmpty || copy.projects.contains(key), copy.session != session, !isStillRunning(copy) else { return nil }
            let onDisk = try? String(contentsOfFile: copy.path, encoding: .utf8)
            if onDisk?.isSameText(as: copy.text) == true {
                remove(url)
                return nil
            }
            return RecoverableFile(
                copy: url, originalPath: copy.path, cachedContent: copy.text, timestamp: copy.writtenAt,
                isDraft: copy.isDraft, savedText: copy.savedText, projectRoot: project
            )
        }
        .sorted { ($0.originalPath, $0.timestamp) < ($1.originalPath, $1.timestamp) }
    }

    /// Whether another Burin, still open, wrote it. One that took the process
    /// number later did not.
    private func isStillRunning(_ copy: Copy) -> Bool {
        guard copy.process != ProcessInfo.processInfo.processIdentifier,
              let app = NSRunningApplication(processIdentifier: copy.process), !app.isTerminated else { return false }
        return app.launchDate.map { $0 <= copy.writtenAt } ?? true
    }

    private func remove(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch where (error as NSError).code != NSFileNoSuchFileError {
            crashCopiesLog.error("Failed to remove \(url.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return
        } catch {}
        written[url] = nil
    }

    fileprivate static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func key(_ project: String) -> String {
        HarnCanonicalSessionStore(projectRoot: URL(fileURLWithPath: project)).projectRoot.path
    }
}

// MARK: - Recoverable file model

struct RecoverableFile: Identifiable, Sendable {
    /// Where the copy is.
    let copy: URL
    let originalPath: String
    let cachedContent: String
    let timestamp: Date
    /// An untitled file that was never saved.
    let isDraft: Bool
    /// What the file held when the edits were made, as a digest.
    fileprivate let savedText: String
    let projectRoot: String?

    var id: URL { copy }

    // Both are looked up when asked: in agent mode the question waits until the
    // person is back in the editor, and the agent can write files until then.
    var originalFileExists: Bool { FileManager.default.fileExists(atPath: originalPath) }

    /// The file is no longer what the edits were made to.
    var changedOnDisk: Bool {
        guard !isDraft, let onDisk = try? String(contentsOfFile: originalPath, encoding: .utf8) else { return false }
        return CrashCopies.digest(onDisk) != savedText
    }

    var fileName: String {
        URL(fileURLWithPath: originalPath).lastPathComponent
    }

    var relativePath: String {
        if let root = projectRoot, originalPath.hasPrefix(root) {
            return String(originalPath.dropFirst(root.count + 1))
        }
        return originalPath
    }

    var formattedTimestamp: String {
        Self.timestampFormatter.string(from: timestamp)
    }

    /// Where restoring puts the text. An untitled file takes a new name rather
    /// than another file's place.
    @MainActor
    func destination(openDocuments: [String: DocumentModel]) -> String {
        guard isDraft else { return originalPath }
        let isTaken = originalFileExists || openDocuments[originalPath].map {
            !$0.content.isEmpty && !$0.content.isSameText(as: cachedContent)
        } == true
        guard isTaken else { return originalPath }
        let original = URL(fileURLWithPath: originalPath)
        return UntitledFilePlanner.nextUntitledPath(
            selectedFilePath: original.deletingLastPathComponent().path, projectRoot: projectRoot,
            openDocumentPaths: Set(openDocuments.keys), preferredExtension: original.pathExtension
        )
    }

    /// What restoring would do that the person may not expect.
    @MainActor
    func warning(openDocuments: [String: DocumentModel]) -> String? {
        if isDraft {
            return destination(openDocuments: openDocuments) == originalPath ? nil
                : String(localized: "This name is in use, so it opens under a new one.")
        }
        if let open = openDocuments[originalPath], open.hasUnsavedChanges, !open.content.isSameText(as: cachedContent) {
            return String(localized: "This file is open with other unsaved changes. Restoring replaces them, and Undo brings them back.")
        }
        return changedOnDisk
            ? String(localized: "The file has changed since this copy was made. Restoring replaces the newer text, and Undo brings it back.")
            : nil
    }

    private static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .medium
        return f
    }()
}
