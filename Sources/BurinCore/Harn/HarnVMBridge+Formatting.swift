//
//  HarnVMBridge+Formatting.swift
//  BurinCore
//
//  Pure formatting helpers for Harn VM bridge payloads and logs.
//

import Foundation

/// Where one redacted Harn stderr line should land under the current verbosity.
enum HarnStderrEmission: Equatable, Sendable {
    case processStderr(String)
    case unifiedLog(String)
    case none
}

extension HarnVMBridge {
    static func sessionPromptBlocks(task: String, promptContent: [HarnValue]? = nil) -> [ACPValue] {
        // An explicit empty list asks Harn to continue a saved message by ID.
        if let promptContent {
            return promptContent.map { $0.toACPValue() }
        }
        guard !task.isEmpty else { return [] }
        return [
            .object([
                "type": .string("text"),
                "text": .string(task)
            ])
        ]
    }

    public static func subagentResumeDirective(
        handle: String,
        input: ACPValue? = nil,
        continueTranscript: Bool = true
    ) -> String {
        var fields: [String] = [
            "\"handle\": \(jsonStringLiteral(handle))",
            "\"continue_transcript\": \(continueTranscript ? "true" : "false")"
        ]
        if let input, let encoded = compactJSONString(input) {
            fields.insert("\"input\": \(encoded)", at: 1)
        }
        return "Operator requested child-agent resume. Dispatch `subagent_resume({\(fields.joined(separator: ", "))})`."
    }

    public static func subagentCancelDirective(handle: String) -> String {
        "Operator requested child-agent cancellation. Dispatch `__host_worker_close(\(jsonStringLiteral(handle)))`."
    }

    /// Replace any `Authorization: <token>` or bare `Bearer <token>` in
    /// the supplied stderr text with `[REDACTED]` so host-side debug logs
    /// don't surface VM credentials in Console.app or crash reports.
    static func redactSensitiveHeaders(_ text: String) -> String {
        var redacted = text
        let patterns: [String] = [
            #"(?i)Authorization:\s*\S+"#,
            #"(?i)Bearer\s+[A-Za-z0-9._\-=+/]+"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(redacted.startIndex..<redacted.endIndex, in: redacted)
            redacted = regex.stringByReplacingMatches(
                in: redacted, options: [], range: range, withTemplate: "[REDACTED]"
            )
        }
        return CredentialSecretValueRedactor.redactValues(in: redacted, replacement: "[REDACTED]")
    }

    /// Opt-in that restores the complete redacted Harn stderr mirror.
    ///
    /// Default Burin launches keep routine ACP lifecycle/info lines off process
    /// stderr; warnings/errors and unrecognized failure text still mirror.
    static func isVerboseHarnStderrMirroringEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if envFlagEnabled(environment["BURIN_HARN_STDERR_VERBOSE"]) {
            return true
        }
        if envFlagEnabled(environment["BURIN_VERBOSE_STARTUP"]) {
            return true
        }
        let level = environment["HARN_LOG_LEVEL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch level {
        case "trace", "debug":
            return true
        default:
            return false
        }
    }

    /// Whether a redacted Harn stderr line should reach process stderr.
    ///
    /// Always true in verbose mode. Otherwise suppresses routine lifecycle and
    /// structured info/debug/trace lines while preserving warnings, errors, and
    /// unrecognized failure text (panics, stack traces, bridge diagnostics).
    static func shouldMirrorHarnStderrLine(_ line: String, verbose: Bool) -> Bool {
        switch harnStderrEmission(for: line, verbose: verbose) {
        case .processStderr:
            return true
        case .unifiedLog, .none:
            return false
        }
    }

    /// Routing decision for one redacted Harn stderr line.
    static func harnStderrEmission(
        for line: String,
        verbose: Bool
    ) -> HarnStderrEmission {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .none }
        if verbose || !isRoutineHarnLifecycleOrInfoStderrLine(trimmed) {
            return .processStderr(trimmed)
        }
        return .unifiedLog(trimmed)
    }

    /// Apply the quiet-by-default child log level when the operator has not
    /// asked for verbose Harn stderr and has not set `HARN_LOG_LEVEL`.
    static func withDefaultHarnLogLevel(_ environment: [String: String]) -> [String: String] {
        var env = environment
        let existing = env["HARN_LOG_LEVEL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard existing.isEmpty else { return env }
        guard !isVerboseHarnStderrMirroringEnabled(environment: env) else { return env }
        env["HARN_LOG_LEVEL"] = "warn"
        return env
    }

    private static func isRoutineHarnLifecycleOrInfoStderrLine(_ line: String) -> Bool {
        if line.hasPrefix("[INFO]") || line.hasPrefix("[DEBUG]") || line.hasPrefix("[TRACE]") {
            return true
        }
        let lower = line.lowercased()
        if lower.contains("[harn] warning:") || lower.contains("[harn] error:") {
            return false
        }
        // Only suppress known Harn lifecycle banners. Do not match arbitrary
        // failure text that happens to mention readiness.
        guard lower.contains("[harn]") else { return false }
        if lower.contains("server ready") || lower.contains("mcp: connected to") {
            return true
        }
        return false
    }

    private static func envFlagEnabled(_ raw: String?) -> Bool {
        guard let raw else { return false }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on", "debug", "trace":
            return true
        default:
            return false
        }
    }

    private static func compactJSONString(_ value: ACPValue) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func jsonStringLiteral(_ value: String) -> String {
        compactJSONString(.string(value)) ?? "\"\""
    }
}
