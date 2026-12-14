//
//  EditorStateProvider.swift
//  burin
//
//  Singleton that collects live editor state for typed host capabilities.
//

import Foundation
import os

/// Represents a code scope (function, class, etc.) containing the cursor
struct ScopeInfo {
    let name: String
    let startLine: Int
    let endLine: Int
}

private let editorStateProviderLogger = Logger(subsystem: "com.burin.code", category: "EditorStateProvider")

@MainActor
final class EditorStateProvider: ObservableObject {
    static let shared = EditorStateProvider()

    /// Currently open file path
    var activeFilePath: String?

    /// All open tab paths (ordered)
    var openTabPaths: [String] = []

    /// Recently-activated file paths, most recent first. Used by the command
    /// palette to surface "bounce back" targets when the query is empty.
    private(set) var recentlyOpenedFiles: [String] = []
    private let recentlyOpenedLimit = 20

    /// Record that `path` just became the active file. Moves it to the front
    /// of `recentlyOpenedFiles` (deduped) and trims to the limit.
    func recordRecentlyOpened(_ path: String) {
        recentlyOpenedFiles.removeAll { $0 == path }
        recentlyOpenedFiles.insert(path, at: 0)
        if recentlyOpenedFiles.count > recentlyOpenedLimit {
            recentlyOpenedFiles.removeLast(recentlyOpenedFiles.count - recentlyOpenedLimit)
        }
    }

    /// Paths with unsaved changes
    var unsavedPaths: Set<String> = []

    /// Current cursor position
    var cursorLine: Int = 1
    var cursorColumn: Int = 1

    /// Visible line range in the editor
    var visibleLineRange: ClosedRange<Int> = 1...50

    /// Currently selected text in the editor (empty if no selection)
    var selectedText: String = ""

    /// All active editor selections for the current buffer. Agent-facing APIs
    /// still consume the primary selection so multi-caret edits never surprise
    /// code actions or prompt context assembly.
    var selections: [EditorSelection] = [EditorSelection(location: 0)]

    var primarySelection: EditorSelection {
        selections.first ?? EditorSelection(location: 0)
    }

    /// Project root path, set from ContentView when a project is opened
    var projectRoot: String = ""

    /// Get smart context for the active file: containing function/class + imports.
    /// Falls back to visible lines if function scope detection isn't available.
    /// Returns nil if no file is open or can't be read.
    func visibleFileContext() -> String? {
        guard let path = activeFilePath else { return nil }
        guard let content = readFile(at: path) else { return nil }
        let lines = content.components(separatedBy: "\n")
        guard !lines.isEmpty else { return nil }

        let relativePath: String
        let root = projectRoot.hasSuffix("/") ? projectRoot : projectRoot + "/"
        if !projectRoot.isEmpty, path.hasPrefix(root) {
            relativePath = String(path.dropFirst(root.count))
        } else {
            relativePath = URL(fileURLWithPath: path).lastPathComponent
        }

        var parts: [String] = []
        parts.append("Currently viewing \(relativePath)")

        // Extract imports (first N lines that are imports/includes)
        let importLines = lines.prefix(30).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("import ") || trimmed.hasPrefix("from ") ||
                   trimmed.hasPrefix("#include") || trimmed.hasPrefix("using ") ||
                   trimmed.hasPrefix("require") || trimmed.hasPrefix("use ")
        }
        if !importLines.isEmpty {
            parts.append("Imports: " + importLines.joined(separator: "; "))
        }

        // Try to find the function/class containing the cursor
        let cursorLine = cursorLine - 1 // Convert to 0-based
        let scopeContext = extractContainingScope(lines: lines, cursorLine: cursorLine)

        if let scope = scopeContext {
            parts.append("Cursor is inside: \(scope.name) (lines \(scope.startLine + 1)-\(scope.endLine + 1))")
            // Show the containing scope with line numbers
            let scopeStart = max(0, scope.startLine)
            let scopeEnd = min(lines.count, scope.endLine + 1)
            let maxScopeLines = 50 // Cap scope context
            let effectiveEnd = min(scopeEnd, scopeStart + maxScopeLines)
            let scopeLines = lines[scopeStart..<effectiveEnd]
            let numbered = scopeLines.enumerated().map { (i, line) in
                String(format: "%4d | %@", scopeStart + i + 1, line)
            }.joined(separator: "\n")
            parts.append("```\n\(numbered)\n```")
            if effectiveEnd < scopeEnd {
                parts.append("... (\(scopeEnd - effectiveEnd) more lines in this scope)")
            }
        } else {
            // Fallback: visible lines capped at 30
            let start = max(0, visibleLineRange.lowerBound - 1)
            let maxLines = 30
            let end = min(min(lines.count, visibleLineRange.upperBound), start + maxLines)
            guard start < end else { return parts.joined(separator: "\n") }
            let visibleLines = lines[start..<end]
            let numbered = visibleLines.enumerated().map { (i, line) in
                String(format: "%4d | %@", start + i + 1, line)
            }.joined(separator: "\n")
            parts.append("(lines \(visibleLineRange.lowerBound)-\(end)):\n```\n\(numbered)\n```")
        }

        return parts.joined(separator: "\n")
    }

    /// Find the function/class/struct scope containing the cursor line.
    /// Uses simple brace/indent matching (no LSP needed — fast and synchronous).
    private func extractContainingScope(lines: [String], cursorLine: Int) -> ScopeInfo? {
        guard cursorLine >= 0, cursorLine < lines.count else { return nil }

        guard let declarationPattern = try? NSRegularExpression(
            pattern: "^\\s*((?:public|private|internal|open|fileprivate|static|override|async|@\\w+\\s+)*(?:func|class|struct|enum|protocol|interface|def|fn|function)\\s+\\w+)",
            options: []
        )
        else {
            editorStateProviderLogger.error("Failed to compile declaration regex for scope extraction")
            return nil
        }

        for lineIdx in stride(from: cursorLine, through: 0, by: -1) {
            let line = lines[lineIdx]
            let nsLine = line as NSString
            guard let match = declarationPattern.firstMatch(in: line, range: NSRange(location: 0, length: nsLine.length)) else { continue }

            let declText = nsLine.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)

            if let scope = findBraceScope(declText: declText, startLine: lineIdx, lines: lines) { return scope }
            if let scope = findIndentScope(declText: declText, startLine: lineIdx, lines: lines) { return scope }
        }
        return nil
    }

    private func findBraceScope(declText: String, startLine: Int, lines: [String]) -> ScopeInfo? {
        var braceDepth = 0
        var foundOpenBrace = false
        for endIdx in startLine..<lines.count {
            for char in lines[endIdx] {
                if char == "{" { braceDepth += 1; foundOpenBrace = true }
                if char == "}" { braceDepth -= 1 }
            }
            if foundOpenBrace && braceDepth <= 0 {
                return ScopeInfo(name: declText, startLine: startLine, endLine: endIdx)
            }
        }
        return nil
    }

    private func findIndentScope(declText: String, startLine: Int, lines: [String]) -> ScopeInfo? {
        let declIndent = lines[startLine].prefix(while: { $0 == " " || $0 == "\t" }).count
        var endIdx = startLine
        for nextIdx in (startLine + 1)..<lines.count {
            let nextLine = lines[nextIdx]
            if nextLine.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            if nextLine.prefix(while: { $0 == " " || $0 == "\t" }).count <= declIndent { break }
            endIdx = nextIdx
        }
        return endIdx > startLine ? ScopeInfo(name: declText, startLine: startLine, endLine: endIdx) : nil
    }

    private func readFile(at path: String) -> String? {
        do {
            return try String(contentsOfFile: path, encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            editorStateProviderLogger.error("Failed to read editor context file \(path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return nil
        }
    }

    /// Compile the full state snapshot
    func snapshot() -> EditorSnapshot {
        let diagnostics = DiagnosticsManager.shared
        let lsp = LSPManager.shared

        return EditorSnapshot(
            activeFile: activeFilePath,
            openTabs: openTabPaths.map { path in
                let fileName = URL(fileURLWithPath: path).lastPathComponent
                let isUnsaved = unsavedPaths.contains(path)
                return TabInfo(path: path, fileName: fileName, isUnsaved: isUnsaved)
            },
            cursorLine: cursorLine,
            cursorColumn: cursorColumn,
            visibleLines: visibleLineRange,
            diagnosticSummary: DiagnosticSummary(
                errorCount: diagnostics.errorCount,
                warningCount: diagnostics.warningCount,
                fileErrors: diagnostics.diagnostics.mapValues { entries in
                    entries.filter { $0.severity == .error }.map {
                        "\($0.line + 1): \($0.message)"
                    }
                }.filter { !$0.value.isEmpty }
            ),
            activeLanguageServers: lsp.activeServers.filter { $0.value }.map { $0.key },
            unsavedFileCount: unsavedPaths.count
        )
    }

    private init() {}
}

struct EditorSnapshot {
    let activeFile: String?
    let openTabs: [TabInfo]
    let cursorLine: Int
    let cursorColumn: Int
    let visibleLines: ClosedRange<Int>
    let diagnosticSummary: DiagnosticSummary
    let activeLanguageServers: [String]
    let unsavedFileCount: Int

    func asText() -> String {
        var lines: [String] = []

        lines.append("=== Editor state ===")

        if let active = activeFile {
            lines.append("Active file: \(active)")
            lines.append("Cursor: line \(cursorLine), col \(cursorColumn)")
            lines.append("Visible lines: \(visibleLines.lowerBound)-\(visibleLines.upperBound)")
        } else {
            lines.append("No file open")
        }

        lines.append("")
        lines.append("Open tabs (\(openTabs.count)):")
        for tab in openTabs {
            let marker = tab.isUnsaved ? " [unsaved]" : ""
            let active = tab.path == activeFile ? " *" : ""
            lines.append("  \(tab.fileName)\(marker)\(active)")
        }

        if unsavedFileCount > 0 {
            lines.append("")
            lines.append("Unsaved files: \(unsavedFileCount)")
        }

        lines.append("")
        lines.append("Diagnostics: \(diagnosticSummary.errorCount) errors, \(diagnosticSummary.warningCount) warnings")
        if !diagnosticSummary.fileErrors.isEmpty {
            for (file, errors) in diagnosticSummary.fileErrors.sorted(by: { $0.key < $1.key }) {
                let fileName = URL(fileURLWithPath: file).lastPathComponent
                lines.append("  \(fileName):")
                for err in errors.prefix(5) {
                    lines.append("    \(err)")
                }
            }
        }

        if !activeLanguageServers.isEmpty {
            lines.append("")
            lines.append("Language servers: \(activeLanguageServers.joined(separator: ", "))")
        }

        return lines.joined(separator: "\n")
    }
}

struct TabInfo {
    let path: String
    let fileName: String
    let isUnsaved: Bool
}

struct DiagnosticSummary {
    let errorCount: Int
    let warningCount: Int
    let fileErrors: [String: [String]]  // file path -> error messages
}
