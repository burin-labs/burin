//
//  CodeFoldingService.swift
//  burin
//
//  Detects foldable regions in source code (brace-delimited blocks, indentation
//  blocks, multi-line comments) and manages fold state.
//

import Foundation

/// A foldable region in source code
struct FoldRange: Identifiable, Equatable, Sendable {
    let id = UUID()
    /// 0-based start line (the line with the opening delimiter)
    let startLine: Int
    /// 0-based end line (the line with the closing delimiter)
    let endLine: Int
    /// The kind of fold region
    let kind: FoldKind

    var lineCount: Int { endLine - startLine + 1 }

    var hidesTrailingBoundaryLine: Bool {
        kind == .heading
    }

    static func == (lhs: FoldRange, rhs: FoldRange) -> Bool {
        lhs.startLine == rhs.startLine && lhs.endLine == rhs.endLine
    }
}

enum FoldKind: Sendable {
    case braces        // { ... }
    case comment       // /* ... */ or multi-line //
    case imports       // consecutive import lines
    case indentation   // Python/YAML indentation blocks
    case heading       // Markdown heading hierarchy
    case templateBlock // Harn prompt {{ if }}/{{ for }}/{{ section }}/{{ raw }}
}

/// Manages fold state for a document
class CodeFoldingState: ObservableObject {
    /// Set of 0-based start lines that are currently folded
    @Published var foldedLines: Set<Int> = []
    /// All detected fold ranges for the current document
    @Published var foldRanges: [FoldRange] = []

    func toggleFold(at startLine: Int) {
        if foldedLines.contains(startLine) {
            foldedLines.remove(startLine)
        } else {
            foldedLines.insert(startLine)
        }
    }

    func isFolded(at startLine: Int) -> Bool {
        foldedLines.contains(startLine)
    }

    func foldAll() {
        foldedLines = Set(foldRanges.map(\.startLine))
    }

    func unfoldAll() {
        foldedLines.removeAll()
    }

    /// Get the fold range starting at a given line, if any
    func foldRange(at startLine: Int) -> FoldRange? {
        foldRanges.first { $0.startLine == startLine }
    }

    /// Check if a line is hidden because it's inside a folded region
    func isLineHidden(_ line: Int) -> Bool {
        for startLine in foldedLines {
            if let range = foldRange(at: startLine) {
                let hiddenEnd = range.hidesTrailingBoundaryLine ? range.endLine : max(range.startLine, range.endLine - 1)
                if line > range.startLine && line <= hiddenEnd {
                    return true
                }
            }
        }
        return false
    }

    /// Returns visible line numbers (0-based) given current fold state
    func visibleLines(totalLines: Int) -> [Int] {
        (0..<totalLines).filter { !isLineHidden($0) }
    }
}

/// Detects foldable regions in source code
enum FoldRangeDetector {

    /// Detect all foldable regions in the given text
    static func detectRanges(in text: String, language: String) -> [FoldRange] {
        let lines = text.components(separatedBy: "\n")
        var ranges: [FoldRange] = []

        let detectors = LanguageRegistry.shared.foldDetectors(forExtension: language)

        // With no language at all, brace folding is right more often than none.
        if detectors.contains(.braces) || language.isEmpty {
            ranges.append(contentsOf: detectBraceRanges(lines: lines))
        }

        if detectors.contains(.indentation) {
            ranges.append(contentsOf: detectIndentRanges(lines: lines))
        }

        if detectors.contains(.markdownHeadings) {
            ranges.append(contentsOf: detectMarkdownHeadingRanges(lines: lines))
        }

        if detectors.contains(.templateDirectives) {
            ranges.append(contentsOf: detectTemplateDirectiveRanges(in: text))
        }

        // Detect multi-line comments
        ranges.append(contentsOf: detectCommentRanges(lines: lines))

        // Detect consecutive import blocks
        ranges.append(contentsOf: detectImportRanges(lines: lines, language: language))

        // Filter out single-line "ranges" and sort
        return ranges.filter { $0.lineCount > 1 }
            .sorted { $0.startLine < $1.startLine }
    }

    // MARK: - Markdown heading folding

    private static func detectMarkdownHeadingRanges(lines: [String]) -> [FoldRange] {
        var ranges: [FoldRange] = []
        var headingStack: [(line: Int, level: Int)] = []
        var inFence = false

        for (lineIdx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
                continue
            }

            guard !inFence, let level = markdownHeadingLevel(for: trimmed) else {
                continue
            }

            while let last = headingStack.last, last.level >= level {
                headingStack.removeLast()
                let endLine = lastNonEmptyLine(before: lineIdx, in: lines)
                if endLine > last.line {
                    ranges.append(FoldRange(startLine: last.line, endLine: endLine, kind: .heading))
                }
            }

            headingStack.append((line: lineIdx, level: level))
        }

        let trailingEndLine = lastNonEmptyLine(before: lines.count, in: lines)
        while let last = headingStack.popLast() {
            if trailingEndLine > last.line {
                ranges.append(FoldRange(startLine: last.line, endLine: trailingEndLine, kind: .heading))
            }
        }

        return ranges
    }

    private static func markdownHeadingLevel(for trimmedLine: String) -> Int? {
        guard trimmedLine.hasPrefix("#") else { return nil }

        let level = trimmedLine.prefix { $0 == "#" }.count
        guard (1...6).contains(level) else { return nil }

        let remainder = trimmedLine.dropFirst(level)
        guard remainder.first == " " || remainder.first == "\t" else { return nil }
        return level
    }

    private static func lastNonEmptyLine(before upperBound: Int, in lines: [String]) -> Int {
        guard !lines.isEmpty else { return 0 }
        var index = min(upperBound - 1, lines.count - 1)
        while index >= 0 {
            if !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                return index
            }
            index -= 1
        }
        return 0
    }

    // MARK: - Brace-based folding

    private struct BraceParserState {
        var inBlockComment = false
        var inString = false
        var stringChar: Character = "\""
    }

    /// Advance past a block comment character; returns the new index and whether the comment ended.
    private static func advanceBlockComment(chars: [Character], at i: Int) -> (newIndex: Int, ended: Bool) {
        if chars[i] == "*" && i + 1 < chars.count && chars[i + 1] == "/" {
            return (i + 2, true)
        }
        return (i + 1, false)
    }

    /// Advance past a string character; returns the new index and whether the string ended.
    private static func advanceString(chars: [Character], at i: Int, quote: Character) -> (newIndex: Int, ended: Bool) {
        if chars[i] == "\\" { return (i + 2, false) }
        if chars[i] == quote { return (i + 1, true) }
        return (i + 1, false)
    }

    /// Check if the character at position `i` starts a comment or string literal.
    /// Returns the updated state and index, or nil if the character is a normal code character.
    private static func handleNonCodeStart(
        chars: [Character], at i: Int, state: inout BraceParserState
    ) -> Int? {
        let ch = chars[i]
        if ch == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
            state.inBlockComment = true
            return i + 2
        }
        if ch == "/" && i + 1 < chars.count && chars[i + 1] == "/" {
            return chars.count // skip rest of line
        }
        if ch == "\"" || ch == "'" || ch == "`" {
            state.inString = true
            state.stringChar = ch
            return i + 1
        }
        return nil
    }

    /// Process a single character in the brace scanner. Returns the next index.
    private static func processBraceChar(
        chars: [Character], at i: Int,
        state: inout BraceParserState
    ) -> (nextIndex: Int, brace: Character?) {
        if state.inBlockComment {
            let (next, ended) = advanceBlockComment(chars: chars, at: i)
            if ended { state.inBlockComment = false }
            return (next, nil)
        }
        if state.inString {
            let (next, ended) = advanceString(chars: chars, at: i, quote: state.stringChar)
            if ended { state.inString = false }
            return (next, nil)
        }
        if let next = handleNonCodeStart(chars: chars, at: i, state: &state) {
            return (next, nil)
        }
        let ch = chars[i]
        let braceChar: Character? = (ch == "{" || ch == "}") ? ch : nil
        return (i + 1, braceChar)
    }

    private static func detectBraceRanges(lines: [String]) -> [FoldRange] {
        var ranges: [FoldRange] = []
        var braceStack: [(line: Int, depth: Int)] = []
        var depth = 0
        var state = BraceParserState()

        for (lineIdx, line) in lines.enumerated() {
            let chars = Array(line)
            var i = 0

            while i < chars.count {
                let (next, brace) = processBraceChar(chars: chars, at: i, state: &state)
                if let brace {
                    if brace == "{" {
                        depth += 1
                        braceStack.append((line: lineIdx, depth: depth))
                    } else if let lastOpen = braceStack.last, lastOpen.depth == depth {
                        braceStack.removeLast()
                        if lineIdx > lastOpen.line {
                            ranges.append(FoldRange(startLine: lastOpen.line, endLine: lineIdx, kind: .braces))
                        }
                        depth = max(0, depth - 1)
                    } else {
                        depth = max(0, depth - 1)
                    }
                }
                i = next
            }
        }

        return ranges
    }

    // MARK: - Indentation-based folding

    private static func detectIndentRanges(lines: [String]) -> [FoldRange] {
        var ranges: [FoldRange] = []

        for (lineIdx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }

            // Lines ending with : are potential fold points (def, class, if, for, etc.)
            guard trimmed.hasSuffix(":") else { continue }

            let baseIndent = indentLevel(of: line)

            // Find the end of the indented block
            var endLine = lineIdx
            for j in (lineIdx + 1)..<lines.count {
                let nextLine = lines[j]
                let nextTrimmed = nextLine.trimmingCharacters(in: .whitespaces)
                if nextTrimmed.isEmpty { continue } // Skip blank lines

                if indentLevel(of: nextLine) > baseIndent {
                    endLine = j
                } else {
                    break
                }
            }

            if endLine > lineIdx {
                ranges.append(FoldRange(startLine: lineIdx, endLine: endLine, kind: .indentation))
            }
        }

        return ranges
    }

    private static func indentLevel(of line: String) -> Int {
        var level = 0
        for ch in line {
            if ch == " " { level += 1 } else if ch == "\t" { level += 4 } else { break }
        }
        return level
    }

    // MARK: - Multi-line comment folding

    private static func detectCommentRanges(lines: [String]) -> [FoldRange] {
        var ranges: [FoldRange] = []
        var commentStart: Int?

        for (lineIdx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("/*") && commentStart == nil {
                commentStart = lineIdx
            }
            if trimmed.hasSuffix("*/") || trimmed.contains("*/") {
                if let start = commentStart, lineIdx > start {
                    ranges.append(FoldRange(startLine: start, endLine: lineIdx, kind: .comment))
                }
                commentStart = nil
            }
        }

        // Also detect consecutive // comment blocks (3+ lines)
        var consecutiveStart: Int?
        var consecutiveEnd: Int?

        for (lineIdx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") {
                if consecutiveStart == nil {
                    consecutiveStart = lineIdx
                }
                consecutiveEnd = lineIdx
            } else {
                if let start = consecutiveStart, let end = consecutiveEnd, end - start >= 2 {
                    ranges.append(FoldRange(startLine: start, endLine: end, kind: .comment))
                }
                consecutiveStart = nil
                consecutiveEnd = nil
            }
        }
        // Handle trailing comment block
        if let start = consecutiveStart, let end = consecutiveEnd, end - start >= 2 {
            ranges.append(FoldRange(startLine: start, endLine: end, kind: .comment))
        }

        return ranges
    }

    // MARK: - Import block folding

    private static func detectImportRanges(lines: [String], language: String) -> [FoldRange] {
        guard let importKeywords = LanguageRegistry.shared.importKeywords(forExtension: language) else {
            return []
        }

        var ranges: [FoldRange] = []
        var importStart: Int?
        var importEnd: Int?

        for (lineIdx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let isImport = importKeywords.contains { trimmed.hasPrefix($0) }

            if isImport {
                if importStart == nil { importStart = lineIdx }
                importEnd = lineIdx
            } else if !trimmed.isEmpty {
                if let start = importStart, let end = importEnd, end - start >= 2 {
                    ranges.append(FoldRange(startLine: start, endLine: end, kind: .imports))
                }
                importStart = nil
                importEnd = nil
            }
        }

        if let start = importStart, let end = importEnd, end - start >= 2 {
            ranges.append(FoldRange(startLine: start, endLine: end, kind: .imports))
        }

        return ranges
    }
}
