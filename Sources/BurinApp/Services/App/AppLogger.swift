//
//  AppLogger.swift
//  burin
//
//  Structured logging for the Burin IDE.
//
//  Log file: ~/.burin/logs/burin.jsonl (JSON Lines format). A full file
//  becomes burin.old.jsonl, which replaces the one before it.
//

import BurinCore
import Foundation
import os.log

/// Structured log entry
struct LogEntry: Codable {
    let timestamp: String
    let level: String
    let event: String
    let data: [String: String]?
    let error: String?
}

/// Centralized structured logger for the Burin app.
///
/// All file I/O is serialized on a private utility queue and the logger holds
/// only immutable, `Sendable` state (the JSON encoder is created locally per
/// write), so it is genuinely (compiler-checked) `Sendable` — safe to share
/// via `static let shared` from any thread without `@unchecked`.
final class AppLogger: Sendable {
    static let shared = AppLogger()

    private let osLog = Logger(subsystem: "com.burin.code", category: "general")
    private let logFileURL: URL
    private let maximumBytes: Int
    private let queue = DispatchQueue(label: "com.burin.logger", qos: .utility)

    init(
        directory logDir: URL = URL(fileURLWithPath: BurinPlatformPaths.burinFile("logs"), isDirectory: true),
        maximumBytes: Int = 10_000_000
    ) {
        self.maximumBytes = maximumBytes
        do {
            try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        } catch {
            self.osLog.error("Failed to create log directory \(logDir.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
        self.logFileURL = logDir.appendingPathComponent("burin.jsonl")
    }

    // MARK: - Public API

    func info(_ event: String, data: [String: String]? = nil) {
        log(level: "info", event: event, data: data)
    }

    func warn(_ event: String, data: [String: String]? = nil) {
        log(level: "warn", event: event, data: data)
    }

    func error(_ event: String, error: String? = nil, data: [String: String]? = nil) {
        log(level: "error", event: event, data: data, error: error)
    }

    // MARK: - Private

    private func log(level: String, event: String, data: [String: String]? = nil, error: String? = nil) {
        let entry = LogEntry(
            timestamp: SharedISO8601.stringWithFractionalSeconds(from: Date()),
            level: level,
            event: event,
            data: data,
            error: error
        )

        // Log to os.log for Console.app
        switch level {
        case "error": osLog.error("\(event): \(error ?? "") \(data?.description ?? "")")
        case "warn": osLog.warning("\(event): \(data?.description ?? "")")
        default: osLog.info("\(event): \(data?.description ?? "")")
        }

        // Append to JSON Lines file
        queue.async { [weak self] in
            guard let self = self else { return }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let jsonData: Data
            do {
                jsonData = try encoder.encode(entry)
            } catch {
                self.osLog.error("Failed to encode log entry \(event, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return
            }
            guard var line = String(data: jsonData, encoding: .utf8) else {
                self.osLog.error("Failed to render log entry \(event, privacy: .public) as UTF-8 text")
                return
            }
            line += "\n"
            if let lineData = line.data(using: .utf8) {
                self.rotateIfFull()
                if FileManager.default.fileExists(atPath: self.logFileURL.path) {
                    do {
                        let handle = try FileHandle(forWritingTo: self.logFileURL)
                        handle.seekToEndOfFile()
                        handle.write(lineData)
                        handle.closeFile()
                    } catch {
                        self.osLog.error("Failed to append log entry to \(self.logFileURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    }
                } else {
                    do {
                        try lineData.write(to: self.logFileURL)
                    } catch {
                        self.osLog.error("Failed to write log file \(self.logFileURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
        }
    }

    /// Moves a full log aside. Runs on `queue`, before each line is added.
    private func rotateIfFull() {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: logFileURL.path),
              let size = attributes[.size] as? Int, size >= maximumBytes else { return }
        let previous = logFileURL.deletingPathExtension().appendingPathExtension("old.jsonl")
        try? FileManager.default.removeItem(at: previous)
        do {
            try FileManager.default.moveItem(at: logFileURL, to: previous)
        } catch {
            osLog.error("Failed to rotate log file \(self.logFileURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Waits until every line logged so far is in the file.
    func flush() {
        queue.sync {}
    }
}
