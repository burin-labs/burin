//
//  StickyScrollProvider.swift
//  burin
//
//  Computes sticky scroll headers from tree-sitter AST data or fallback
//  brace/indentation detection for unsupported languages.
//

import Foundation

/// A single sticky scroll header to pin at the top of the editor.
struct StickyScrollHeader: Identifiable, Equatable {
    let id: Int // uses line number as id
    /// 1-based line number in the source
    let line: Int
    /// The source text of this line
    let text: String
    /// Nesting depth (0 = top-level)
    let depth: Int
    /// Scope kind (function, class, struct, enum, interface, method, etc.)
    let kind: String

    static func == (lhs: StickyScrollHeader, rhs: StickyScrollHeader) -> Bool {
        lhs.line == rhs.line && lhs.text == rhs.text && lhs.depth == rhs.depth
    }
}

/// Computes which scope headers should be pinned at the top of the editor.
struct StickyScrollProvider {

    /// Maximum number of sticky lines shown at once
    static let maxStickyLines = 5

    /// Compute sticky headers for a given visible position.
    ///
    /// - Parameters:
    ///   - firstVisibleLine: 1-based first visible line in the editor
    ///   - content: The full source code
    ///   - lineStarts: UTF-16 offset of each line start in `content`
    ///   - cachedScopes: Pre-computed tree-sitter scopes (cached on content change)
    ///   - foldRanges: Fallback fold ranges for unsupported languages
    /// - Returns: An array of sticky headers, ordered outer to inner
    static func computeStickyHeaders(
        for firstVisibleLine: Int,
        content: String,
        lineStarts: [Int],
        cachedScopes: [ScopeRange]?,
        foldRanges: [FoldRange] = []
    ) -> [StickyScrollHeader] {
        // Use cached tree-sitter scopes if available
        if let scopes = cachedScopes {
            return headersFromScopes(scopes, firstVisibleLine: firstVisibleLine, content: content, lineStarts: lineStarts)
        }

        // Fallback: use fold ranges (brace/indentation based)
        return headersFromFoldRanges(foldRanges, firstVisibleLine: firstVisibleLine, content: content, lineStarts: lineStarts)
    }

    /// Text of one 0-based line without its line break; empty when out of range.
    private static func lineText(_ line: Int, content: String, lineStarts: [Int]) -> String {
        guard lineStarts.indices.contains(line) else { return "" }
        let text = content as NSString
        let end = NativeEditorSelectionEngine.contentEndOfLine(line, lineStarts: lineStarts, text: text)
        return text.substring(with: NSRange(location: lineStarts[line], length: end - lineStarts[line]))
    }

    /// Build sticky headers from tree-sitter scope ranges.
    private static func headersFromScopes(
        _ scopes: [ScopeRange],
        firstVisibleLine: Int,
        content: String,
        lineStarts: [Int]
    ) -> [StickyScrollHeader] {
        // Find all scopes that contain the first visible line
        // (scope started before/at firstVisibleLine and ends after it)
        let containingScopes = scopes.filter { scope in
            scope.startLine < firstVisibleLine && scope.endLine >= firstVisibleLine
        }

        // Sort by depth (outer first), then by start line
        let sorted = containingScopes.sorted { a, b in
            if a.depth != b.depth { return a.depth < b.depth }
            return a.startLine < b.startLine
        }

        // Take at most maxStickyLines
        let limited = Array(sorted.prefix(maxStickyLines))

        return limited.map { scope in
            StickyScrollHeader(
                id: scope.startLine,
                line: scope.startLine,
                text: lineText(scope.startLine - 1, content: content, lineStarts: lineStarts),
                depth: scope.depth,
                kind: scope.kind
            )
        }
    }

    /// Build sticky headers from brace/indentation fold ranges (fallback).
    private static func headersFromFoldRanges(
        _ foldRanges: [FoldRange],
        firstVisibleLine: Int,
        content: String,
        lineStarts: [Int]
    ) -> [StickyScrollHeader] {
        let visibleLine0 = firstVisibleLine - 1 // Convert to 0-based for FoldRange

        // Find fold ranges that contain the first visible line
        // FoldRange uses 0-based lines
        let containing = foldRanges.filter { range in
            range.startLine < visibleLine0 && range.endLine >= visibleLine0
                && (range.kind == .braces || range.kind == .indentation)
        }

        // Sort by start line (outer scopes first)
        let sorted = containing.sorted { $0.startLine < $1.startLine }
        let limited = Array(sorted.prefix(maxStickyLines))

        return limited.enumerated().map { idx, range in
            StickyScrollHeader(
                id: range.startLine + 1,
                line: range.startLine + 1, // Convert back to 1-based
                text: lineText(range.startLine, content: content, lineStarts: lineStarts),
                depth: idx,
                kind: "block"
            )
        }
    }
}
