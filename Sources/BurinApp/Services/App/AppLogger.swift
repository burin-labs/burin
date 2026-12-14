//
//  AppLogger.swift
//  burin
//
//  Structured logging for the Burin IDE. Logs agent actions, tool calls,
//  costs, and errors to a JSON log file for observability and debugging.
//
//  Log file: ~/.burin/logs/burin.jsonl (JSON Lines format)
//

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
    private let queue = DispatchQueue(label: "com.burin.logger", qos: .utility)

    private init() {
        let logDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".burin/logs")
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

    // MARK: - Agent-specific logging

    func logToolCall(tool: String, input: String, duration: TimeInterval, isError: Bool) {
        log(level: isError ? "warn" : "info", event: "tool_call", data: [
            "tool": tool,
            "input": String(input.prefix(200)),
            "duration_ms": String(Int(duration * 1000)),
            "is_error": String(isError)
        ])
    }

    func logAgentTurn(steps: Int, tokens: Int, cost: Double, model: String) {
        log(level: "info", event: "agent_turn", data: [
            "steps": String(steps),
            "tokens": String(tokens),
            "cost_usd": String(format: "%.4f", cost),
            "model": model
        ])
    }

    func logModelRoute(from: String, to: String, reason: String) {
        log(level: "info", event: "model_route", data: [
            "from": from,
            "to": to,
            "reason": reason
        ])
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

    /// Rotate log file if it exceeds 10MB
    func rotateIfNeeded() {
        queue.async { [weak self] in
            guard let self = self else { return }
            let attrs: [FileAttributeKey: Any]
            do {
                attrs = try FileManager.default.attributesOfItem(atPath: self.logFileURL.path)
            } catch {
                self.osLog.error("Failed to inspect log file attributes for \(self.logFileURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return
            }
            guard let size = attrs[.size] as? Int, size > 10_000_000 else { return }

            let backupURL = self.logFileURL.deletingPathExtension().appendingPathExtension("old.jsonl")
            do {
                try FileManager.default.removeItem(at: backupURL)
            } catch {
                if (error as NSError).code != NSFileNoSuchFileError {
                    self.osLog.error("Failed to remove existing log backup \(backupURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
            do {
                try FileManager.default.moveItem(at: self.logFileURL, to: backupURL)
            } catch {
                self.osLog.error("Failed to rotate log file \(self.logFileURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
