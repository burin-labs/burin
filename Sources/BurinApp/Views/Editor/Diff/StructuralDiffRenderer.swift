//
//  StructuralDiffRenderer.swift
//  burin
//
//  Syntax-aware, difftastic-style diff rendering for the agent-edit review
//  surface (UnifiedDiffReviewView). Mirrors the Rust TUI's structural diff:
//  each line is syntax-colored by the file's language instead of collapsing to
//  one flat add/remove hue, and an adjacent removed+added pair gets word-level
//  intra-line emphasis so only the spans that actually changed are highlighted.
//
//  This is render-only. It produces `AttributedString`s for display; the
//  apply/stage path (PendingEditsManager) is untouched and never consults this.
//

import Foundation
import AppKit
import SwiftUI

// MARK: - DiffSyntaxRenderer

/// Builds syntax-highlighted, change-tinted `AttributedString`s for diff lines.
/// Degrades gracefully to a flat tinted line when no language grammar matches.
///
/// MainActor-isolated: diff rendering only ever runs from SwiftUI view bodies,
/// and the shared `MultiLanguageHighlighter` caches per-language parser sessions
/// that are not `Sendable`. The word-level diff helpers (`splitWords`,
/// `wordSpans`, `pairedIndices`) are pure and isolation-agnostic in practice but
/// stay under the same actor for a single, simple ownership story.
@MainActor
enum DiffSyntaxRenderer {

    /// Shared highlighter. `MultiLanguageHighlighter` caches per-language
    /// tree-sitter sessions internally, so reusing one instance avoids
    /// re-creating parsers on every line.
    private static let highlighter = MultiLanguageHighlighter()

    /// Map a file path to the language token `MultiLanguageHighlighter` expects
    /// (the lowercased file extension). Empty when there is no extension.
    static func language(forPath path: String) -> String {
        (path as NSString).pathExtension.lowercased()
    }

    /// Whether the given extension gets syntax colors. When false, callers fall
    /// back to flat per-line rendering. Asks for the language's highlighting
    /// source rather than probing output, so a lone identifier (which a real
    /// grammar still leaves as `.text`) is not mistaken for "no grammar".
    static func hasGrammar(for language: String) -> Bool {
        !language.isEmpty && MultiLanguageHighlighter.hasHighlighting(for: language)
    }

    // MARK: - Hunk rendering

    /// Display text for every line of `hunk`, in order.
    ///
    /// Each side of the hunk is highlighted as one document (context plus
    /// deletions for the old side, context plus additions for the new), so a
    /// line inside a multi-line string or comment keeps its real color. A
    /// changed line without a counterpart takes `tint`; a paired line dims what
    /// it shares with its counterpart and bolds what changed. A file with no
    /// grammar renders every line flat in its `tint`.
    static func attributedLines(
        for hunk: DiffHunk,
        filePath: String,
        fontSize: CGFloat,
        colors: ThemeColors,
        tint: (DiffLineType) -> Color
    ) -> [AttributedString] {
        let regular = Font.burin(fontSize, design: .monospaced)
        let bold = Font.burin(fontSize, weight: .bold, design: .monospaced)
        let language = language(forPath: filePath)
        guard hasGrammar(for: language) else {
            return hunk.lines.map { line in
                var flat = AttributedString(line.text)
                flat.font = regular
                flat.foregroundColor = tint(line.type)
                return flat
            }
        }

        let oldRoles = lineRoles(hunk.lines, side: .deletion, language: language)
        let newRoles = lineRoles(hunk.lines, side: .addition, language: language)
        let pairs = pairedIndices(in: hunk.lines)

        func syntaxColor(_ role: TokenType) -> Color {
            Color(nsColor: highlighter.colorForTokenType(role, colors: colors))
        }
        var rendered: [AttributedString] = []
        for (index, line) in hunk.lines.enumerated() {
            let roles = (line.type == .deletion ? oldRoles[index] : newRoles[index]) ?? []
            let length = (line.text as NSString).length
            guard line.type != .context else {
                rendered.append(styled(line.text, roles: roles, in: 0..<length, font: regular) { syntaxColor($0) })
                continue
            }
            guard let pairedIndex = pairs[index] else {
                var whole = AttributedString(line.text)
                whole.font = regular
                whole.foregroundColor = tint(line.type).opacity(0.85)
                rendered.append(whole)
                continue
            }
            let paired = hunk.lines[pairedIndex].text
            let spans = wordSpans(
                oldLine: line.type == .deletion ? line.text : paired,
                newLine: line.type == .deletion ? paired : line.text,
                side: line.type
            )
            var result = AttributedString()
            var offset = 0
            for span in spans {
                let end = offset + (span.text as NSString).length
                if span.changed {
                    var changed = AttributedString(span.text)
                    changed.font = bold
                    changed.foregroundColor = tint(line.type).opacity(0.85)
                    result.append(changed)
                } else {
                    result.append(styled(line.text, roles: roles, in: offset..<end, font: regular) { syntaxColor($0).opacity(0.55) })
                }
                offset = end
            }
            rendered.append(result)
        }
        return rendered
    }

    /// Per-UTF-16-unit roles for each line on one side of the hunk, keyed by
    /// line index. Lines that are not on that side are absent.
    private static func lineRoles(_ lines: [DiffLine], side: DiffLineType, language: String) -> [Int: [TokenType]] {
        let excluded: DiffLineType = side == .deletion ? .addition : .deletion
        let members = lines.indices.filter { lines[$0].type != excluded }
        let document = members.map { lines[$0].text }.joined(separator: "\n")
        let length = (document as NSString).length
        var roles = [TokenType](repeating: .text, count: length)
        for span in highlighter.spans(for: document, language: language, in: NSRange(location: 0, length: length)) {
            for unit in span.range.location..<NSMaxRange(span.range) { roles[unit] = span.token }
        }
        var result: [Int: [TokenType]] = [:]
        var offset = 0
        for index in members {
            let lineLength = (lines[index].text as NSString).length
            result[index] = Array(roles[offset..<(offset + lineLength)])
            offset += lineLength + 1
        }
        return result
    }

    /// `text[range]`, one run per role, each in `color(role)`.
    private static func styled(
        _ text: String,
        roles: [TokenType],
        in range: Range<Int>,
        font: Font,
        color: (TokenType) -> Color
    ) -> AttributedString {
        let units = text as NSString
        var result = AttributedString()
        var start = range.lowerBound
        while start < range.upperBound {
            let role = start < roles.count ? roles[start] : .text
            var end = start + 1
            while end < range.upperBound, (end < roles.count ? roles[end] : .text) == role { end += 1 }
            var run = AttributedString(units.substring(with: NSRange(start..<end)))
            run.font = font
            run.foregroundColor = color(role)
            result.append(run)
            start = end
        }
        return result
    }

    // MARK: - Intra-line word diff

    /// A contiguous run of characters within one line, flagged as changed or
    /// unchanged relative to its paired line.
    struct WordSpan: Equatable {
        let text: String
        let changed: Bool
    }

    /// Split a line into word/whitespace/punctuation tokens for word-level
    /// diffing. Keeps separators as their own tokens so reconstruction is exact.
    static func splitWords(_ line: String) -> [String] {
        guard !line.isEmpty else { return [] }
        var tokens: [String] = []
        var current = ""
        var currentIsWord: Bool?

        func flush() {
            if !current.isEmpty { tokens.append(current) }
            current = ""
        }

        for ch in line {
            let isWord = ch.isLetter || ch.isNumber || ch == "_"
            if currentIsWord == nil {
                currentIsWord = isWord
                current.append(ch)
            } else if isWord == currentIsWord {
                current.append(ch)
            } else {
                flush()
                currentIsWord = isWord
                current.append(ch)
            }
        }
        flush()
        return tokens
    }

    /// Compute word-level change spans for a removed/added line pair using the
    /// shared collection diff over word tokens. `keep == .deletion` returns the spans
    /// for the old line; `.addition` returns spans for the new line. Unchanged
    /// (`equal`) words are dimmed; inserted/deleted words are emphasized.
    static func wordSpans(oldLine: String, newLine: String, side: DiffLineType) -> [WordSpan] {
        let oldWords = splitWords(oldLine)
        let newWords = splitWords(newLine)
        let ops = DiffEngine.editScript(old: oldWords, new: newWords)

        var spans: [WordSpan] = []
        for op in ops {
            switch op {
            case .equal(let oldIndex, let newIndex):
                let text = side == .deletion ? oldWords[oldIndex] : newWords[newIndex]
                append(&spans, text: text, changed: false)
            case .delete(let oldIndex):
                if side == .deletion {
                    append(&spans, text: oldWords[oldIndex], changed: true)
                }
            case .insert(let newIndex):
                if side == .addition {
                    append(&spans, text: newWords[newIndex], changed: true)
                }
            }
        }
        return spans
    }

    /// Coalesce consecutive spans with the same `changed` flag.
    private static func append(_ spans: inout [WordSpan], text: String, changed: Bool) {
        if let last = spans.last, last.changed == changed {
            spans[spans.count - 1] = WordSpan(text: last.text + text, changed: changed)
        } else {
            spans.append(WordSpan(text: text, changed: changed))
        }
    }

    // MARK: - Line pairing

    /// Identify adjacent removed+added line pairs within a hunk's line list so
    /// intra-line emphasis can be applied. Returns, for each line index, the
    /// index of its paired counterpart (or nil). A deletion immediately
    /// followed by an addition is paired one-to-one.
    static func pairedIndices(in lines: [DiffLine]) -> [Int: Int] {
        var pairs: [Int: Int] = [:]
        var index = 0
        while index < lines.count {
            // Gather a contiguous block of deletions followed by additions.
            guard lines[index].type == .deletion else { index += 1; continue }
            var deletions: [Int] = []
            var cursor = index
            while cursor < lines.count, lines[cursor].type == .deletion {
                deletions.append(cursor)
                cursor += 1
            }
            var additions: [Int] = []
            while cursor < lines.count, lines[cursor].type == .addition {
                additions.append(cursor)
                cursor += 1
            }
            // Pair them positionally for as many as overlap.
            let count = min(deletions.count, additions.count)
            for offset in 0..<count {
                pairs[deletions[offset]] = additions[offset]
                pairs[additions[offset]] = deletions[offset]
            }
            index = cursor
        }
        return pairs
    }
}
