//
//  VSCodeThemeFile.swift
//  BurinCore
//
//  Decoder + translator for VS Code-format theme JSON. The bundled themes in
//  `Resources/themes/` are stored in this format so we can drop in any
//  published VS Code theme without rewriting it.
//
//  Translation produces a flat `ExtensionThemeFile` (the existing in-memory
//  schema) so the SwiftUI layer keeps a single code path for both bundled and
//  user-imported themes.
//

import Foundation

public struct VSCodeThemeFile: Codable, Sendable {
    public let name: String?
    public let type: String?
    public let colors: [String: String]?
    public let tokenColors: [TokenColorEntry]?

    public init(
        name: String? = nil,
        type: String? = nil,
        colors: [String: String]? = nil,
        tokenColors: [TokenColorEntry]? = nil
    ) {
        self.name = name
        self.type = type
        self.colors = colors
        self.tokenColors = tokenColors
    }

    public var isDark: Bool {
        let normalized = (type ?? "dark").lowercased()
        return !(normalized == "light" || normalized == "hc-light")
    }
}

public struct TokenColorEntry: Codable, Sendable {
    public let scope: TokenScope?
    public let settings: TokenSettings

    public init(scope: TokenScope?, settings: TokenSettings) {
        self.scope = scope
        self.settings = settings
    }
}

public enum TokenScope: Codable, Sendable {
    case single(String)
    case multi([String])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let single = try? container.decode(String.self) {
            self = .single(single)
            return
        }
        if let multi = try? container.decode([String].self) {
            self = .multi(multi)
            return
        }
        throw DecodingError.typeMismatch(
            TokenScope.self,
            DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "scope must be a string or array of strings"
            )
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .single(let value): try container.encode(value)
        case .multi(let values): try container.encode(values)
        }
    }

    public var scopes: [String] {
        switch self {
        case .single(let value): return [value]
        case .multi(let values): return values
        }
    }
}

public struct TokenSettings: Codable, Sendable {
    public let foreground: String?
    public let background: String?
    public let fontStyle: String?

    public init(foreground: String? = nil, background: String? = nil, fontStyle: String? = nil) {
        self.foreground = foreground
        self.background = background
        self.fontStyle = fontStyle
    }
}

public enum VSCodeThemeImportError: LocalizedError, Equatable {
    case readFailed(String)
    case decodeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .readFailed(let detail): return "Could not read theme file: \(detail)"
        case .decodeFailed(let detail): return "Theme file is not valid JSON: \(detail)"
        }
    }
}

public enum VSCodeThemeImporter {
    /// Load a VS Code theme file from disk and translate it into the flat
    /// `ExtensionThemeFile` schema. `unknownColorKeys` will contain any
    /// `colors.*` entries the translator did not recognise; callers can warn
    /// about them but should not fail (per acceptance criteria).
    public static func load(
        from filePath: String,
        idOverride: String? = nil
    ) throws -> (file: ExtensionThemeFile, unknownColorKeys: [String]) {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: filePath))
        } catch {
            throw VSCodeThemeImportError.readFailed(error.localizedDescription)
        }
        return try decode(data, idOverride: idOverride)
    }

    public static func decode(
        _ data: Data,
        idOverride: String? = nil
    ) throws -> (file: ExtensionThemeFile, unknownColorKeys: [String]) {
        let theme: VSCodeThemeFile
        do {
            theme = try JSONDecoder().decode(VSCodeThemeFile.self, from: data)
        } catch {
            throw VSCodeThemeImportError.decodeFailed(error.localizedDescription)
        }
        return translate(theme, idOverride: idOverride)
    }

    /// Map a VS Code theme onto Burin's flat colour slots. Unknown color keys
    /// are returned for caller diagnostics (per the issue's "warn but don't
    /// fail" acceptance criterion).
    public static func translate(
        _ theme: VSCodeThemeFile,
        idOverride: String? = nil
    ) -> (file: ExtensionThemeFile, unknownColorKeys: [String]) {
        let colors = theme.colors ?? [:]
        var unknown: [String] = []
        for key in colors.keys where !Self.knownColorKeys.contains(key) {
            unknown.append(key)
        }

        let token = SyntaxTokenLookup(theme.tokenColors ?? [])

        let file = ExtensionThemeFile(
            id: idOverride,
            name: theme.name,
            author: nil,
            description: nil,
            version: nil,
            isDark: theme.isDark,
            editorBackground: colors["editor.background"],
            editorForeground: colors["editor.foreground"],
            editorLineNumber: colors["editorLineNumber.foreground"]
                ?? colors["editorLineNumber.activeForeground"],
            editorCursor: colors["editorCursor.foreground"],
            editorSelection: colors["editor.selectionBackground"],
            panelBackground: colors["sideBar.background"]
                ?? colors["panel.background"]
                ?? colors["editorGroupHeader.tabsBackground"],
            panelForeground: colors["sideBar.foreground"]
                ?? colors["panel.foreground"]
                ?? colors["foreground"],
            panelBorder: colors["sideBar.border"]
                ?? colors["panel.border"]
                ?? colors["editorGroup.border"],
            panelAccent: colors["focusBorder"]
                ?? colors["activityBarBadge.background"]
                ?? colors["button.background"],
            syntaxKeyword: token.foreground(for: ["keyword", "keyword.control", "storage"]),
            syntaxString: token.foreground(for: ["string", "string.quoted"]),
            syntaxComment: token.foreground(for: ["comment", "comment.line", "comment.block"]),
            syntaxNumber: token.foreground(for: ["constant.numeric", "constant.language.numeric"]),
            syntaxType: token.foreground(for: [
                "entity.name.type", "entity.name.class", "support.type", "storage.type"
            ]),
            syntaxFunction: token.foreground(for: [
                "entity.name.function", "support.function", "meta.function"
            ])
        )
        return (file, unknown)
    }

    /// Color keys the translator consumes. Anything not in this set will be
    /// surfaced as an "unknown" warning when importing a VS Code theme.
    static let knownColorKeys: Set<String> = [
        "foreground",
        "focusBorder",
        "editor.background",
        "editor.foreground",
        "editor.selectionBackground",
        "editorCursor.foreground",
        "editorLineNumber.foreground",
        "editorLineNumber.activeForeground",
        "editorGroup.border",
        "editorGroupHeader.tabsBackground",
        "sideBar.background",
        "sideBar.foreground",
        "sideBar.border",
        "panel.background",
        "panel.foreground",
        "panel.border",
        "activityBarBadge.background",
        "button.background"
    ]
}

/// Indexed lookup over a theme's `tokenColors` array. Scopes are walked
/// shortest-prefix-wins so "keyword" matches before "keyword.control" when both
/// are queried, with the more specific scope still preferred when supplied.
private struct SyntaxTokenLookup {
    private let entries: [(scopes: [String], foreground: String?)]

    init(_ tokenColors: [TokenColorEntry]) {
        self.entries = tokenColors.map { entry in
            (entry.scope?.scopes ?? [], entry.settings.foreground)
        }
    }

    func foreground(for preferredScopes: [String]) -> String? {
        for scope in preferredScopes {
            if let match = entries.first(where: { $0.scopes.contains(scope) })?.foreground {
                return match
            }
        }
        // Fall back to prefix match (VS Code semantics).
        for scope in preferredScopes {
            if let match = entries.first(where: { entry in
                entry.scopes.contains(where: { $0.hasPrefix(scope + ".") })
            })?.foreground {
                return match
            }
        }
        return nil
    }
}
