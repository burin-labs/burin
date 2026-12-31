//
//  EditorActions+Scope.swift
//  burin
//

import SwiftUI

// MARK: - EditorView Scope & Pragma Helpers

extension EditorView {

    func scopeLabel(_ scope: OutlineScope) -> String {
        "\(symbolKindName(scope.kind)) \(scope.name)".trimmingCharacters(in: .whitespaces)
    }

    private func symbolKindName(_ kind: Int) -> String {
        switch kind {
        case 5:  return "class"
        case 6:  return "method"
        case 7:  return "property"
        case 10: return "enum"
        case 11: return "interface"
        case 12: return "func"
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
