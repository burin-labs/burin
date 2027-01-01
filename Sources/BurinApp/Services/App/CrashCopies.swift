//
//  CrashCopies.swift
//  burin
//
//  Copies of unsaved text, so that a crash loses none. Each is kept with the
//  file's own project and offered when that project is next opened. A copy goes
//  away only when its text is safe elsewhere or the person discards it.
//

import AppKit
import BurinCore
import CryptoKit
import os

private let crashCopiesLog = Logger(subsystem: "com.burin.code", category: "CrashCopies")

@MainActor
final class CrashCopies {
    static let shared = CrashCopies(
        burinFolder: URL(fileURLWithPath: BurinPlatformPaths.burinDirectory).appendingPathComponent("recovery/unsaved"),
        mayWrite: { WorkspaceTrustStore.effectiveTrustLevel(projectRoot: $0).allowsProjectCapabilities }
    )

    private struct Copy: Codable {
        var path: String
        var project: String?
        var isDraft: Bool
        var writtenAt: Date
        /// The run of Burin that wrote it.
        var session: UUID
        var process: Int32
        var text: String
    }

    private let session = UUID()
    /// For files without a project, and for projects that cannot be written to.
    private let burinFolder: URL
    private let mayWrite: (_ project: String) -> Bool
    /// What this run has written.
    private var written: [URL: (path: String, text: String)] = [:]

    init(burinFolder: URL, mayWrite: @escaping (_ project: String) -> Bool) {
        self.burinFolder = burinFolder
        self.mayWrite = mayWrite
    }

    /// Makes this run's copies match `unsaved`. New ones are written before old
    /// ones go, and those of an earlier run are left for the person to settle.
    func update(_ unsaved: [DocumentModel]) {
        var kept: Set<URL> = []
        for document in unsaved where !document.isUntitledDraft || !document.content.isEmpty {
            // Another window can hold the same edits.
            if kept.contains(where: { written[$0]?.path == document.filePath && written[$0]?.text.isSameText(as: document.content) == true }) { continue }
            if let url = write(document, besides: kept) {
                kept.insert(url)
            } else {
                // An older copy is better than none.
                kept.formUnion(written.filter { $0.value.path == document.filePath }.keys)
            }
        }
        for url in written.keys where !kept.contains(url) { remove(url) }
    }

    /// What earlier runs left for a project, oldest first for each file.
    func left(in project: String) -> [RecoverableFile] {
        let found = copies(in: Self.folder(in: project)) + copies(in: burinFolder).filter { $1.project == nil || $1.project == project }
        return found.compactMap { url, copy in
            guard copy.session != session, !isStillRunning(copy) else { return nil }
            let onDisk = try? String(contentsOfFile: copy.path, encoding: .utf8)
            if onDisk?.isSameText(as: copy.text) == true {
                remove(url)
                return nil
            }
            return RecoverableFile(
                copy: url, originalPath: copy.path, cachedContent: copy.text, timestamp: copy.writtenAt,
                originalFileExists: FileManager.default.fileExists(atPath: copy.path), isDraft: copy.isDraft, projectRoot: project
            )
        }
        .sorted { ($0.originalPath, $0.timestamp) < ($1.originalPath, $1.timestamp) }
    }

    func remove(_ files: [RecoverableFile]) {
        for file in files { remove(file.copy) }
    }

    private static func folder(in project: String) -> URL {
        URL(fileURLWithPath: project).appendingPathComponent(".burin/unsaved")
    }

    private func write(_ document: DocumentModel, besides taken: Set<URL>) -> URL? {
        let path = document.filePath, text = document.content
        // A path can be longer than a file name may be.
        let digest = SHA256.hash(data: Data(path.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        var name = "\(digest)-\(session.uuidString)"
        // Two windows can hold different edits to one file.
        while taken.contains(where: { $0.lastPathComponent == name + ".burin-unsaved" }) { name += "-2" }
        name += ".burin-unsaved"

        var folders = [burinFolder]
        if let project = document.project, mayWrite(project) { folders.insert(Self.folder(in: project), at: 0) }
        for folder in folders {
            let url = folder.appendingPathComponent(name)
            if written[url]?.text.isSameText(as: text) == true, FileManager.default.fileExists(atPath: url.path) { return url }
            let copy = Copy(path: path, project: document.project, isDraft: document.isUntitledDraft, writtenAt: Date(),
                            session: session, process: ProcessInfo.processInfo.processIdentifier, text: text)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try JSONEncoder().encode(copy).write(to: url, options: .atomic)
                written[url] = (path, text)
                return url
            } catch {
                crashCopiesLog.error("Failed to write a copy in \(folder.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            }
        }
        return nil
    }

    private func copies(in folder: URL) -> [(URL, Copy)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "burin-unsaved" }.compactMap { url in
            do {
                return (url, try JSONDecoder().decode(Copy.self, from: Data(contentsOf: url)))
            } catch {
                crashCopiesLog.error("Failed to read \(url.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
                return nil
            }
        }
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
}

// MARK: - Recoverable file model

struct RecoverableFile: Identifiable {
    /// Where the copy is.
    let copy: URL
    let originalPath: String
    let cachedContent: String
    let timestamp: Date
    let originalFileExists: Bool
    /// An untitled file that was never saved.
    let isDraft: Bool
    let projectRoot: String?

    var id: URL { copy }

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

    private static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .medium
        return f
    }()
}
