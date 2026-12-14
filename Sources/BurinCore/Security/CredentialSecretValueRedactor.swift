//
//  CredentialSecretValueRedactor.swift
//  BurinCore
//
//  Redacts high-confidence provider credential values embedded in otherwise
//  non-sensitive text fields before they are persisted or rendered.
//

import Foundation

public enum CredentialSecretValueRedactor {
    // Self-identifying secret token shapes come from the canonical
    // `CredentialSecretCatalog` (generated from harn-secret-catalog, precision ==
    // HIGH) so this stays in lockstep with the Harn runtime's secret_scan and the
    // TUI redactor rather than carrying a parallel list that drifts and leaks.
    // Each pattern is applied case-sensitively and independently: several bake in
    // case (`AKIA`, `eyJ`, `AIza`) or inline flags (`(?s)` for PEM blocks), so
    // folding them into one case-insensitive alternation would corrupt them.
    private static let quotedUnwrappedValuePattern = #"(?:(?!\\[nr])[^"'\\\n\r]){8,}"#
    private static let unquotedValuePattern = #"(?:(?!\\[nr])[^\s,;'"\\]){8,}"#
    private static let secretKeyPattern = #"[a-z0-9_-]*(?:api[_-]?key|token|secret|password|credential)"#
    private static let secretAssignmentPattern = [
        #"(?i)\b(\#(secretKeyPattern)|bearer)"#,
        #"(\s*[:=]\s*)"#,
        unquotedValuePattern
    ].joined()
    private static let quotedSecretAssignmentPattern = [
        #"(?i)(^|\\n|[^a-z0-9_-])("#,
        #"["']?\#(secretKeyPattern)["']?"#,
        #"\s*[:=]\s*["']"#,
        #")("#,
        quotedUnwrappedValuePattern,
        #")"#
    ].joined()
    private static let authorizationHeaderPattern = [
        #"(?i)(^|\\n|[^a-z0-9_-])("#,
        #"["']?authorization["']?\s*[:=]\s*["']?"#,
        #")"#,
        #"((?:bearer|basic|token)\s+)"#,
        #"([^\s,;'"\\]{8,})"#
    ].joined()
    private static let authorizationAssignmentPattern = [
        #"(?i)(^|\\n|[^a-z0-9_-])("#,
        #"["']?authorization["']?\s*[:=]\s*["']?"#,
        #")"#,
        #"(?!(?:bearer|basic|token)\s)"#,
        #"([^\s,;'"\\]{8,})"#
    ].joined()

    /// Each pattern with the groups its replacement keeps, in the order they apply,
    /// compiled once: a recorded run redacts thousands of values.
    private static let passes: [(regex: NSRegularExpression, keptGroups: String)] = {
        let ordered = [
            (authorizationHeaderPattern, "$1$2$3"),
            (authorizationAssignmentPattern, "$1$2"),
            (quotedSecretAssignmentPattern, "$1$2"),
            (secretAssignmentPattern, "$1$2")
        ] + CredentialSecretCatalog.highPrecisionPatterns.map { ($0.regex, "") }
        return ordered.compactMap { pattern, kept in
            (try? NSRegularExpression(pattern: pattern)).map { ($0, kept) }
        }
    }()

    public static func redactValues(in text: String, replacement: String = "[redacted]") -> String {
        let template = NSRegularExpression.escapedTemplate(for: replacement)
        var redacted = text
        for pass in passes {
            redacted = pass.regex.stringByReplacingMatches(
                in: redacted,
                range: NSRange(redacted.startIndex..., in: redacted),
                withTemplate: pass.keptGroups + template
            )
        }
        return redacted
    }

    /// Heuristic for a raw token pasted where a logical secret id belongs.
    /// Logical ids like `CRATES_IO_TOKEN` pass; `sk-…`, `ghp_…`, `xoxb-…` or a
    /// 24+ char alphanumeric run do not.
    public static func looksLikeRawSecretValue(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return false }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("sk-") || lower.hasPrefix("ghp_") || lower.hasPrefix("ghs_")
            || lower.hasPrefix("xoxb-") || lower.hasPrefix("xoxp-") || lower.hasPrefix("akia") {
            return true
        }
        return trimmed.count >= 24
            && trimmed.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
    }
}
