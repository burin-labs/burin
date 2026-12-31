//
//  UnsavedChangesManager.swift
//  burin
//
//  Tracks open documents with unsaved changes. Provides quit-time save prompts
//  and crash-recovery caching of unsaved content to .burin/unsaved/.
//

import Foundation
import AppKit
import os

private let unsavedChangesLog = Logger(subsystem: "com.burin.code", category: "UnsavedChanges")

@MainActor
final class UnsavedChangesManager: ObservableObject {
    static let shared = UnsavedChangesManager()

    /// The open documents of every window.
    var openDocuments: [String: DocumentModel] { OpenDocuments.everywhere }

    /// Project root for cache directory
    var projectRoot: String?

    /// When true, `cacheUnsavedContent()` is a no-op. Set after recovery discard
    /// to prevent auto-save from re-creating cache files before docs finish reloading.
    private var cachingSuppressed = false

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
            // Save all synchronously (we're on the main thread during quit)
            for (_, doc) in unsaved {
                // Save synchronously using the file content we already have
                doc.willSave.send()
                if let content = doc.content.data(using: .utf8) {
                    let url = URL(fileURLWithPath: doc.filePath)
                    do {
                        try content.write(to: url, options: .atomic)
                    } catch {
                        unsavedChangesLog.error("Failed to write unsaved document during quit prompt \(doc.filePath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
                    }
                }
            }
            clearCache()
            return .terminateNow

        case .alertSecondButtonReturn:
            // Discard
            clearCache()
            return .terminateNow

        case .alertThirdButtonReturn:
            // Cancel
            return .terminateCancel

        default:
            return .terminateCancel
        }
    }

    // MARK: - Untitled file detection

    nonisolated static func isUntitledPath(_ path: String) -> Bool {
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name == "Untitled" || name.hasPrefix("Untitled-")
    }

    // MARK: - Crash recovery cache

    var cacheDirectory: URL? {
        guard let root = projectRoot else { return nil }
        return URL(fileURLWithPath: root)
            .appendingPathComponent(".burin")
            .appendingPathComponent("unsaved")
    }

    /// Suppress caching until the next `clearCache()` call or explicit resume.
    func suppressCaching() {
        cachingSuppressed = true
    }

    /// Persist unsaved content to disk for crash recovery.
    func cacheUnsavedContent() {
        guard !cachingSuppressed, let cacheDir = cacheDirectory else { return }
        do {
            try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        } catch {
            unsavedChangesLog.error("Failed to create unsaved cache directory \(cacheDir.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return
        }

        // Clear old cache
        do {
            let existing = try FileManager.default.contentsOfDirectory(atPath: cacheDir.path)
            for file in existing {
                do {
                    try FileManager.default.removeItem(atPath: cacheDir.appendingPathComponent(file).path)
                } catch {
                    unsavedChangesLog.error("Failed to remove stale unsaved cache file \(file, privacy: .private(mask: .hash)): \(error.localizedDescription)")
                }
            }
        } catch {
            unsavedChangesLog.error("Failed to enumerate unsaved cache directory \(cacheDir.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
        }

        // Write current unsaved content
        for (path, doc) in unsavedDocuments {
            if Self.isUntitledPath(path) { continue }
            let safeName = path
                .replacingOccurrences(of: "/", with: "__")
                .replacingOccurrences(of: ":", with: "_")
            let cacheFile = cacheDir.appendingPathComponent(safeName + ".burin-unsaved")

            let metadata: [String: String] = [
                "originalPath": path,
                "timestamp": ISO8601DateFormatter().string(from: Date())
            ]
            let wrapper: [String: Any] = [
                "metadata": metadata,
                "content": doc.content
            ]

            do {
                let data = try JSONSerialization.data(withJSONObject: wrapper, options: [.prettyPrinted])
                try data.write(to: cacheFile)
            } catch {
                unsavedChangesLog.error("Failed to write unsaved cache file \(cacheFile.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            }
        }
    }

    /// Restore cached unsaved content for files that are being reopened.
    func restoreCachedContent(for path: String) -> String? {
        guard let cacheDir = cacheDirectory else { return nil }
        let safeName = path
            .replacingOccurrences(of: "/", with: "__")
            .replacingOccurrences(of: ":", with: "_")
        let cacheFile = cacheDir.appendingPathComponent(safeName + ".burin-unsaved")

        do {
            let data = try Data(contentsOf: cacheFile)
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return json?["content"] as? String
        } catch {
            if (error as NSError).code != NSFileReadNoSuchFileError {
                unsavedChangesLog.error("Failed to restore cached content from \(cacheFile.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            }
            return nil
        }
    }

    /// Check if there are any cached unsaved files.
    func hasCachedContent() -> Bool {
        guard let cacheDir = cacheDirectory else { return false }
        let files: [String]
        do {
            files = try FileManager.default.contentsOfDirectory(atPath: cacheDir.path)
        } catch {
            if (error as NSError).code != NSFileReadNoSuchFileError {
                unsavedChangesLog.error("Failed to enumerate cached unsaved files in \(cacheDir.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            }
            return false
        }
        return files.contains { $0.hasSuffix(".burin-unsaved") }
    }

    /// List cached unsaved file paths.
    func cachedFilePaths() -> [String] {
        guard let cacheDir = cacheDirectory else { return [] }
        let files: [String]
        do {
            files = try FileManager.default.contentsOfDirectory(atPath: cacheDir.path)
        } catch {
            if (error as NSError).code != NSFileReadNoSuchFileError {
                unsavedChangesLog.error("Failed to enumerate cached unsaved file paths in \(cacheDir.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            }
            return []
        }

        return files.compactMap { fileName -> String? in
            guard fileName.hasSuffix(".burin-unsaved") else { return nil }
            let cacheFile = cacheDir.appendingPathComponent(fileName)
            let data: Data
            do {
                data = try Data(contentsOf: cacheFile)
            } catch {
                unsavedChangesLog.error("Failed to read cached unsaved file \(cacheFile.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
                return nil
            }
            let json: [String: Any]
            do {
                json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            } catch {
                unsavedChangesLog.error("Failed to decode cached unsaved file \(cacheFile.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
                return nil
            }
            guard let metadata = json["metadata"] as? [String: String],
                  let originalPath = metadata["originalPath"] else {
                unsavedChangesLog.error("Cached unsaved file missing original path metadata \(cacheFile.path, privacy: .private(mask: .hash))")
                return nil
            }
            return originalPath
        }
    }

    func clearCache() {
        guard let cacheDir = cacheDirectory else { return }
        do {
            try FileManager.default.removeItem(at: cacheDir)
        } catch {
            if (error as NSError).code != NSFileNoSuchFileError {
                unsavedChangesLog.error("Failed to clear unsaved cache directory \(cacheDir.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            }
        }
        cachingSuppressed = false
    }

    private init() {}
}
