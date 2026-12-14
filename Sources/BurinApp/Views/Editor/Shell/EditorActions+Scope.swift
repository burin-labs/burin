//
//  EditorActions+Scope.swift
//  burin
//

import SwiftUI
import LSPClient

// MARK: - EditorView Scope & Pragma Helpers

extension EditorView {

    /// Find the innermost symbol scope containing the given line (0-based).
    func findContainingScope(symbols: [LSPSymbolInfo], line: Int) -> String? {
        guard let match = findBestScopeMatch(symbols: symbols, line: line) else { return nil }
        let kindName = symbolKindName(match.kind)
        if kindName.isEmpty {
            return match.name
        }
        return "\(kindName) \(match.name)"
    }

    private func findBestScopeMatch(symbols: [LSPSymbolInfo], line: Int) -> LSPSymbolInfo? {
        var bestMatch: LSPSymbolInfo?
        var bestSize = Int.max

        for symbol in symbols {
            let startLine = symbol.location.range.start.line
            let endLine = symbol.location.range.end.line
            if line >= startLine && line <= endLine {
                let size = endLine - startLine
                if size < bestSize {
                    bestSize = size
                    bestMatch = symbol
                }
            }
        }
        return bestMatch
    }

    private func symbolKindName(_ kind: Int) -> String {
        switch kind {
        case 5:  return "class"
        case 6:  return "method"
        case 10: return "property"
        case 11: return "interface"
        case 12: return "func"
        case 13: return "enum"
        case 23: return "struct"
        default: return ""
        }
    }

    /// Find the most recent MARK pragma at or above cursorLine (1-based).
    func findContainingPragma(pragmas: [(line: Int, name: String)], cursorLine: Int) -> String? {
        var best: String?
        for pragma in pragmas {
            if pragma.line <= cursorLine {
                best = pragma.name
            } else {
                break
            }
        }
        return best
    }
}
