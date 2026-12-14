//
//  CrashDetectionService.swift
//  burin
//
//  Detects whether the previous app session crashed by tracking a PID file.
//  On launch, if an orphaned PID file exists (process not running), the
//  previous session ended abnormally. Combined with recovery files from
//  UnsavedChangesManager, this enables a crash recovery prompt.
//

import Foundation
import os

private let crashDetectionLog = Logger(subsystem: "com.burin.code", category: "CrashDetection")

@MainActor
final class CrashDetectionService {
    static let shared = CrashDetectionService()

    private let pidFileURL: URL

    /// Whether the previous session crashed (set once on launch).
    private(set) var previousSessionCrashed = false

    private init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let recoveryDir = home.appendingPathComponent(".burin/recovery")
        do {
            try FileManager.default.createDirectory(at: recoveryDir, withIntermediateDirectories: true)
        } catch {
            crashDetectionLog.error("Failed to create recovery directory \(recoveryDir.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
        }
        pidFileURL = recoveryDir.appendingPathComponent("pid")
    }

    /// Initializer for testing with an isolated recovery directory.
    init(recoveryDir: URL) {
        do {
            try FileManager.default.createDirectory(at: recoveryDir, withIntermediateDirectories: true)
        } catch {
            crashDetectionLog.error("Failed to create test recovery directory: \(error.localizedDescription)")
        }
        pidFileURL = recoveryDir.appendingPathComponent("pid")
    }

    // MARK: - PID lifecycle

    /// Write the current process PID to disk. Call on launch.
    func writePID() {
        let pid = ProcessInfo.processInfo.processIdentifier
        do {
            try "\(pid)".write(to: pidFileURL, atomically: true, encoding: .utf8)
        } catch {
            crashDetectionLog.error("Failed to write PID file \(self.pidFileURL.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
        }
    }

    /// Remove the PID file on graceful shutdown.
    func clearPID() {
        do {
            try FileManager.default.removeItem(at: pidFileURL)
        } catch {
            if (error as NSError).code != NSFileNoSuchFileError {
                crashDetectionLog.error("Failed to remove PID file \(self.pidFileURL.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            }
        }
    }

    /// Reset the crash flag after the user has handled recovery (restore or discard).
    /// Prevents the recovery dialog from reappearing on subsequent project opens.
    func clearCrashFlag() {
        previousSessionCrashed = false
    }

    // MARK: - Crash detection

    /// Check if the previous session crashed. Call early in the launch sequence,
    /// before `writePID()` overwrites the file.
    func checkForCrash() {
        guard FileManager.default.fileExists(atPath: pidFileURL.path) else {
            previousSessionCrashed = false
            return
        }

        guard let contents = readTextFile(at: pidFileURL),
              let previousPID = Int32(contents.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            // Corrupt PID file — treat as crash
            previousSessionCrashed = true
            return
        }

        // Check if the previous process is still running
        let result = kill(previousPID, 0)
        if result == -1 && errno == ESRCH {
            // Process does not exist — previous session crashed
            previousSessionCrashed = true
        } else {
            // Process still running (another instance) or permission denied — not a crash
            previousSessionCrashed = false
        }
    }

    /// Returns metadata about recoverable files from the unsaved cache.
    func recoverableFiles() -> [RecoverableFile] {
        let unsaved = UnsavedChangesManager.shared
        let root = unsaved.projectRoot
        guard let cacheDir = unsaved.cacheDirectory else { return [] }
        let fm = FileManager.default
        let files: [String]
        do {
            files = try fm.contentsOfDirectory(atPath: cacheDir.path)
        } catch {
            crashDetectionLog.error("Failed to enumerate recovery cache \(cacheDir.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return []
        }

        return files.compactMap { fileName -> RecoverableFile? in
            guard fileName.hasSuffix(".burin-unsaved") else { return nil }
            let cacheFile = cacheDir.appendingPathComponent(fileName)
            guard let data = readData(at: cacheFile),
                  let json = decodeJSONObject(from: data, url: cacheFile),
                  let metadata = json["metadata"] as? [String: String],
                  let originalPath = metadata["originalPath"],
                  let timestampStr = metadata["timestamp"],
                  let content = json["content"] as? String else { return nil }

            let timestamp = ISO8601DateFormatter().date(from: timestampStr) ?? Date()
            let fileExists = fm.fileExists(atPath: originalPath)

            return RecoverableFile(
                originalPath: originalPath,
                cachedContent: content,
                timestamp: timestamp,
                originalFileExists: fileExists,
                projectRoot: root
            )
        }.sorted { $0.originalPath < $1.originalPath }
    }

    private func readTextFile(at url: URL) -> String? {
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch {
            crashDetectionLog.error("Failed to read text file \(url.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return nil
        }
    }

    private func readData(at url: URL) -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch {
            crashDetectionLog.error("Failed to read recovery data \(url.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return nil
        }
    }

    private func decodeJSONObject(from data: Data, url: URL) -> [String: Any]? {
        do {
            return try JSONSerialization.jsonObject(with: data) as? [String: Any]
        } catch {
            crashDetectionLog.error("Failed to decode recovery JSON \(url.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return nil
        }
    }
}

// MARK: - Recoverable file model

struct RecoverableFile: Identifiable {
    let originalPath: String
    let cachedContent: String
    let timestamp: Date
    let originalFileExists: Bool
    let projectRoot: String?

    var id: String { originalPath }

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
