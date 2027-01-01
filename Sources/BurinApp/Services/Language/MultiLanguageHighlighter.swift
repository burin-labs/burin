//
//  MultiLanguageHighlighter.swift
//  burin
//
//  Syntax highlighting for every surface that colors code: the editor, chat
//  code blocks, hover tooltips and diffs. Each language is colored from its
//  tree-sitter grammar's own highlight queries; a `.harn.prompt` file is its
//  Markdown body with the template constructs overlaid.
//

import Foundation
import AppKit
import SwiftUI

// MARK: - Token Type

/// The theme role of a piece of source text.
enum TokenType: UInt8, CaseIterable, Equatable {
    case keyword
    case type
    case function
    case variable
    case constant
    case string
    case number
    case comment
    case `operator`
    case punctuation
    case text

    func color(in colors: ThemeColors) -> NSColor {
        switch self {
        case .keyword:
            return swuiColorToNSColor(colors.syntaxKeyword)
        case .type:
            return swuiColorToNSColor(colors.syntaxType)
        case .function:
            return swuiColorToNSColor(colors.syntaxFunction)
        case .constant, .number:
            return swuiColorToNSColor(colors.syntaxNumber)
        case .string:
            return swuiColorToNSColor(colors.syntaxString)
        case .comment:
            return swuiColorToNSColor(colors.syntaxComment)
        case .variable, .operator, .punctuation, .text:
            return swuiColorToNSColor(colors.editorForeground)
        }
    }
}

// MARK: - MultiLanguageHighlighter

class MultiLanguageHighlighter {
    private var sessions: [TreeSitterLanguage: TreeSitterHighlightSession] = [:]

    /// How a language is colored.
    private enum Source {
        case grammar(TreeSitterLanguage)
        case harnPrompt
    }

    private static let harnPromptID = "harn-prompt"

    /// Whether `language` (an extension, language id or display name) gets
    /// syntax colors at all.
    static func hasHighlighting(for language: String) -> Bool {
        source(for: language) != nil
    }

    private static func source(for language: String) -> Source? {
        if let grammar = TreeSitterLanguage.resolve(language) { return .grammar(grammar) }
        if LanguageRegistry.shared.language(forExtension: language)?.id == harnPromptID { return .harnPrompt }
        return nil
    }

    // MARK: - Public API

    func getAttributedString(for code: String, language: String, colors: ThemeColors, fontSize: CGFloat = 13.0) -> NSAttributedString {
        let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let result = NSMutableAttributedString(string: code, attributes: [
            .foregroundColor: colorForTokenType(.text, colors: colors),
            .font: font
        ])
        let text = code as NSString
        for span in spans(for: code, language: language, in: NSRange(location: 0, length: text.length)) {
            result.addAttribute(.foregroundColor, value: colorForTokenType(span.token, colors: colors), range: span.range)
        }
        return result
    }

    /// The whole of `code` as consecutive (text, role) runs.
    func highlightCode(_ code: String, language: String) -> [(String, TokenType)] {
        let text = code as NSString
        var result: [(String, TokenType)] = []
        var cursor = 0
        for span in spans(for: code, language: language, in: NSRange(location: 0, length: text.length)) {
            if span.range.location > cursor {
                result.append((text.substring(with: NSRange(location: cursor, length: span.range.location - cursor)), .text))
            }
            result.append((text.substring(with: span.range), span.token))
            cursor = NSMaxRange(span.range)
        }
        if cursor < text.length {
            result.append((text.substring(from: cursor), .text))
        }
        return result
    }

    /// Colored spans of `code` inside `range`, sorted and non-overlapping.
    /// Only the edited region is reparsed and only `range` is queried, so the
    /// cost follows the viewport rather than the file.
    func spans(for code: String, language: String, in range: NSRange) -> [SyntaxSpan] {
        switch Self.source(for: language) {
        case .grammar(let grammar):
            return session(for: grammar)?.spans(for: code, in: range) ?? []
        case .harnPrompt:
            return harnPromptSpans(for: code, in: range)
        case nil:
            return []
        }
    }

    /// Whether an edit may have left colors that only `startOver` puts right.
    var mayBeStale: Bool { sessions.values.contains(where: \.mayBeStale) }

    func startOver() {
        for session in sessions.values { session.startOver() }
    }

    func session(for grammar: TreeSitterLanguage) -> TreeSitterHighlightSession? {
        if let session = sessions[grammar] {
            return session
        }
        guard let session = TreeSitterHighlightSession(language: grammar) else { return nil }
        sessions[grammar] = session
        return session
    }

    // MARK: - Color Mapping

    func colorForTokenType(_ type: TokenType, colors: ThemeColors) -> NSColor {
        type.color(in: colors)
    }
}
