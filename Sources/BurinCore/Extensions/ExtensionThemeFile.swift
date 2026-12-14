//
//  ExtensionThemeFile.swift
//  burin
//
//  JSON format for extension-provided and user-imported themes. Decoupled from
//  the (now removed) legacy extension-manifest types: themes are referenced by
//  an `editor.theme` contribution's `file` config key and decoded into this
//  flat, self-contained color model.
//

import Foundation

/// All color fields are hex strings like "#RRGGBB". Missing fields fall back to
/// the built-in theme. The metadata fields (`id`, `name`, `author`,
/// `description`, `version`) describe a theme so it can be shared as a
/// self-contained file in a community ecosystem.
public struct ExtensionThemeFile: Codable, Sendable {
    /// Stable identifier (recommended reverse-domain). Used as the theme key when imported standalone.
    public let id: String?
    /// Human-readable theme name shown in UI.
    public let name: String?
    /// Optional author/credit string.
    public let author: String?
    /// Optional short description.
    public let description: String?
    /// Optional theme version (free-form, e.g. semver).
    public let version: String?
    /// Whether this is a dark theme (defaults to true). Controls which built-in theme is used for fallback colors.
    public let isDark: Bool?
    public let editorBackground: String?
    public let editorForeground: String?
    public let editorLineNumber: String?
    public let editorCursor: String?
    public let editorSelection: String?
    public let panelBackground: String?
    public let panelForeground: String?
    public let panelBorder: String?
    public let panelAccent: String?
    public let syntaxKeyword: String?
    public let syntaxString: String?
    public let syntaxComment: String?
    public let syntaxNumber: String?
    public let syntaxType: String?
    public let syntaxFunction: String?

    public init(
        id: String? = nil,
        name: String? = nil,
        author: String? = nil,
        description: String? = nil,
        version: String? = nil,
        isDark: Bool? = nil,
        editorBackground: String? = nil,
        editorForeground: String? = nil,
        editorLineNumber: String? = nil,
        editorCursor: String? = nil,
        editorSelection: String? = nil,
        panelBackground: String? = nil,
        panelForeground: String? = nil,
        panelBorder: String? = nil,
        panelAccent: String? = nil,
        syntaxKeyword: String? = nil,
        syntaxString: String? = nil,
        syntaxComment: String? = nil,
        syntaxNumber: String? = nil,
        syntaxType: String? = nil,
        syntaxFunction: String? = nil
    ) {
        self.id = id
        self.name = name
        self.author = author
        self.description = description
        self.version = version
        self.isDark = isDark
        self.editorBackground = editorBackground
        self.editorForeground = editorForeground
        self.editorLineNumber = editorLineNumber
        self.editorCursor = editorCursor
        self.editorSelection = editorSelection
        self.panelBackground = panelBackground
        self.panelForeground = panelForeground
        self.panelBorder = panelBorder
        self.panelAccent = panelAccent
        self.syntaxKeyword = syntaxKeyword
        self.syntaxString = syntaxString
        self.syntaxComment = syntaxComment
        self.syntaxNumber = syntaxNumber
        self.syntaxType = syntaxType
        self.syntaxFunction = syntaxFunction
    }
}
