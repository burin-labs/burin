//
//  DocFormatConfig.swift
//  BurinCore
//
//  Language-agnostic documentation format configuration for hover tooltips.
//  Loaded from doc-formats.json — each format defines regex patterns for
//  matching @param, @returns, @throws, etc. in LSP hover markdown output.
//  New doc formats are added by editing the JSON file, no Swift changes needed.
//

import Foundation

public struct DocDirectivePatterns: Codable, Sendable {
    public let paramPatterns: [String]
    public let returnPatterns: [String]
    public let throwsPatterns: [String]
    public let deprecatedPattern: String?
    public let examplePattern: String?
    public let seePattern: String?
    public let linkPattern: String?
    /// Rustdoc-style section headers (e.g. "# Examples") keyed by semantic role.
    public let sectionHeaders: [String: String]?
}

public struct DocFormatEntry: Codable {
    public let languages: [String]
    public let paramPatterns: [String]
    public let returnPatterns: [String]
    public let throwsPatterns: [String]
    public let deprecatedPattern: String?
    public let examplePattern: String?
    public let seePattern: String?
    public let linkPattern: String?
    public let sectionHeaders: [String: String]?

    public var asPatterns: DocDirectivePatterns {
        DocDirectivePatterns(
            paramPatterns: paramPatterns,
            returnPatterns: returnPatterns,
            throwsPatterns: throwsPatterns,
            deprecatedPattern: deprecatedPattern,
            examplePattern: examplePattern,
            seePattern: seePattern,
            linkPattern: linkPattern,
            sectionHeaders: sectionHeaders
        )
    }
}

public struct DocFormatsFile: Codable {
    public let description: String?
    public let formats: [String: DocFormatEntry]
}

public struct DocFormatRegistry: Sendable {
    public static let shared = DocFormatRegistry()

    private let languageToPatterns: [String: DocDirectivePatterns]

    /// Default patterns that work for most C-family doc comment formats.
    public static let defaultPatterns = DocDirectivePatterns(
        paramPatterns: [
            "^@param\\s+\\{([^}]+)\\}\\s+(\\w+)\\s*[-—]?\\s*(.*)",
            "^@param\\s+(\\w+)\\s*[-—]?\\s*(.*)"
        ],
        returnPatterns: [
            "^@returns?\\s+\\{([^}]+)\\}\\s*(.*)",
            "^@returns?\\s+(.*)"
        ],
        throwsPatterns: [
            "^@throws\\s+(.*)"
        ],
        deprecatedPattern: "^@deprecated\\s*(.*)",
        examplePattern: "^@example",
        seePattern: "^@see\\s+(.*)",
        linkPattern: "\\{@link\\s+([^}|]+?)(?:\\|([^}]+))?\\}",
        sectionHeaders: nil
    )

    init() {
        var map: [String: DocDirectivePatterns] = [:]

        if let loaded = Self.loadFromResources() {
            for (_, entry) in loaded.formats {
                let patterns = entry.asPatterns
                for lang in entry.languages {
                    map[lang] = patterns
                }
            }
        }

        languageToPatterns = map
    }

    /// Get doc directive patterns for a language ID (e.g. "typescript", "python").
    /// Falls back to default JSDoc-like patterns if no specific config exists.
    public func patterns(forLanguage languageId: String) -> DocDirectivePatterns {
        languageToPatterns[languageId.lowercased()] ?? Self.defaultPatterns
    }

    private static func loadFromResources() -> DocFormatsFile? {
        guard let url = BurinCoreResources.bundle.url(forResource: "doc-formats", withExtension: "json"),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(DocFormatsFile.self, from: data)
    }
}
