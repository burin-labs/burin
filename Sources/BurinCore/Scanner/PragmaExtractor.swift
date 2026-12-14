//
//  PragmaExtractor.swift
//  BurinCore
//
//  Extracts pragma/MARK comments from source lines. Supports MARK,
//  action items, and fix-me markers across all languages, plus C/C++ #pragma mark.
//

import Foundation

public struct PragmaMatch {
    public let name: String
    public let kind: SymbolKindRS
    public let hasSeparator: Bool
}

public struct PragmaLineMatch {
    public let line: Int
    public let name: String
    public let kind: SymbolKindRS
    public let hasSeparator: Bool
}

public struct PragmaExtractor {

    private struct Pattern: Sendable {
        let prefix: String
        let kind: SymbolKindRS
        let hasSeparator: Bool
    }

    // Patterns for // comment languages (Swift, TS, JS, Go, Rust, Java, Kotlin, C/C++)
    private static let slashPatterns: [Pattern] = [
        Pattern(prefix: "// MARK: - ", kind: .mark, hasSeparator: true),
        Pattern(prefix: "// MARK: -", kind: .mark, hasSeparator: true),
        Pattern(prefix: "// MARK: ", kind: .mark, hasSeparator: false),
        Pattern(prefix: "// MARK:", kind: .mark, hasSeparator: false),
        Pattern(prefix: "// TODO: ", kind: .todo, hasSeparator: false),
        Pattern(prefix: "// TODO:", kind: .todo, hasSeparator: false),
        Pattern(prefix: "// FIXME: ", kind: .fixme, hasSeparator: false),
        Pattern(prefix: "// FIXME:", kind: .fixme, hasSeparator: false)
    ]

    // C/C++ #pragma patterns
    private static let pragmaPatterns: [Pattern] = [
        Pattern(prefix: "#pragma mark - ", kind: .mark, hasSeparator: true),
        Pattern(prefix: "#pragma mark -", kind: .mark, hasSeparator: true),
        Pattern(prefix: "#pragma mark ", kind: .mark, hasSeparator: false)
    ]

    // Python # comment patterns
    private static let hashPatterns: [Pattern] = [
        Pattern(prefix: "# MARK: - ", kind: .mark, hasSeparator: true),
        Pattern(prefix: "# MARK: -", kind: .mark, hasSeparator: true),
        Pattern(prefix: "# MARK: ", kind: .mark, hasSeparator: false),
        Pattern(prefix: "# MARK:", kind: .mark, hasSeparator: false),
        Pattern(prefix: "# TODO: ", kind: .todo, hasSeparator: false),
        Pattern(prefix: "# TODO:", kind: .todo, hasSeparator: false),
        Pattern(prefix: "# FIXME: ", kind: .fixme, hasSeparator: false),
        Pattern(prefix: "# FIXME:", kind: .fixme, hasSeparator: false)
    ]

    /// Extract a pragma from a trimmed source line. Returns nil if line is not a pragma.
    public static func extract(from trimmedLine: String, language: String) -> PragmaMatch? {
        let normalizedLanguage = language.lowercased()
        let usesHashComments = [
            "bash", "py", "python", "pyw", "rb", "ruby", "sh", "toml", "yaml", "yml", "zsh"
        ].contains(normalizedLanguage)
        let isCpp = normalizedLanguage == "cpp" || normalizedLanguage == "cc" || normalizedLanguage == "cxx"
            || normalizedLanguage == "hpp" || normalizedLanguage == "h" || normalizedLanguage == "c"

        // Check // patterns (all languages whose line comments use slash syntax).
        if !usesHashComments {
            if let match = matchPatterns(slashPatterns, in: trimmedLine) {
                return match
            }
        }

        // Check #pragma patterns (C/C++ only)
        if isCpp {
            if let match = matchPatterns(pragmaPatterns, in: trimmedLine) {
                return match
            }
        }

        // Check # patterns for hash-comment languages.
        if usesHashComments {
            if let match = matchPatterns(hashPatterns, in: trimmedLine) {
                return match
            }
        }

        return nil
    }

    /// Extract all pragmas from file content, returning matches with 1-based line numbers.
    public static func extractAll(from content: String, language: String) -> [PragmaLineMatch] {
        let lines = content.components(separatedBy: .newlines)
        var results: [PragmaLineMatch] = []
        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let pragma = extract(from: trimmed, language: language) else { continue }
            results.append(PragmaLineMatch(line: idx + 1, name: pragma.name, kind: pragma.kind, hasSeparator: pragma.hasSeparator))
        }
        return results
    }

    private static func matchPatterns(_ patterns: [Pattern], in line: String) -> PragmaMatch? {
        for pattern in patterns where line.hasPrefix(pattern.prefix) {
            let name = String(line.dropFirst(pattern.prefix.count)).trimmingCharacters(in: .whitespaces)
            let finalName = name.isEmpty ? pattern.kind.rawValue.uppercased() : name
            return PragmaMatch(name: finalName, kind: pattern.kind, hasSeparator: pattern.hasSeparator)
        }
        return nil
    }
}
