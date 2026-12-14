//
//  LSPWorkspaceEditApplier.swift
//  LSPClient
//
//  Applies an LSP `TextEdit` list to in-memory document text. Shared by every
//  surface that materializes a `WorkspaceEdit` (rename, code-action quick
//  fixes, `harn.applyRepair`) so position math lives in exactly one place.
//

import Foundation

public enum LSPWorkspaceEditApplier {
    /// Apply `textEdits` to `content`, returning the edited text. Edits are
    /// applied bottom-up so each edit's range stays valid against the
    /// not-yet-rewritten suffix. Character offsets are interpreted as UTF-16
    /// code units, per the LSP position encoding.
    public static func apply(_ textEdits: [LSPTextEdit], to content: String) -> String {
        var lines = content.components(separatedBy: "\n")
        for textEdit in reverseSorted(textEdits) {
            apply(textEdit, to: &lines)
        }
        return lines.joined(separator: "\n")
    }

    private static func reverseSorted(_ textEdits: [LSPTextEdit]) -> [LSPTextEdit] {
        textEdits.sorted { lhs, rhs in
            if lhs.range.start.line != rhs.range.start.line {
                return lhs.range.start.line > rhs.range.start.line
            }
            return lhs.range.start.character > rhs.range.start.character
        }
    }

    private static func apply(_ textEdit: LSPTextEdit, to lines: inout [String]) {
        let startLine = textEdit.range.start.line
        let endLine = textEdit.range.end.line
        guard startLine >= 0, startLine < lines.count, endLine >= startLine else { return }

        if startLine == endLine {
            let line = lines[startLine]
            let startIndex = index(in: line, utf16Offset: textEdit.range.start.character)
            let endIndex = index(in: line, utf16Offset: textEdit.range.end.character)
            guard startIndex <= endIndex else { return }
            lines[startLine] = String(line[..<startIndex]) + textEdit.newText + String(line[endIndex...])
            return
        }

        guard endLine < lines.count else { return }
        let start = lines[startLine]
        let end = lines[endLine]
        let startIndex = index(in: start, utf16Offset: textEdit.range.start.character)
        let endIndex = index(in: end, utf16Offset: textEdit.range.end.character)
        let replacement = String(start[..<startIndex]) + textEdit.newText + String(end[endIndex...])
        lines.replaceSubrange(startLine...endLine, with: replacement.components(separatedBy: "\n"))
    }

    private static func index(in line: String, utf16Offset: Int) -> String.Index {
        let boundedOffset = min(max(utf16Offset, 0), line.utf16.count)
        return String.Index(utf16Offset: boundedOffset, in: line)
    }
}
