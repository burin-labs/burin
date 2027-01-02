//
//  NativeEditorSelectionEngine.swift
//  burin
//

import Foundation
import AppKit

struct NativeEditorReplacement {
    let range: NSRange
    let string: String
}

struct NativeEditorReplacementPlan {
    let operations: [NativeEditorReplacement]
    let resultingSelections: [NSRange]
}

enum NativeEditorDeleteDirection {
    case backward
    case forward
}

enum NativeEditorVerticalDirection {
    case up
    case down
}

enum NativeEditorSelectionEngine {
    static let maximumSelectionCount = 100

    static func normalizedRanges(_ ranges: [NSRange], textLength: Int) -> [NSRange] {
        var seen: Set<EditorSelection> = []
        var clamped: [NSRange] = []
        let safeLength = max(0, textLength)

        for range in ranges {
            let location = min(max(0, range.location), safeLength)
            let length = min(max(0, range.length), max(0, safeLength - location))
            let selection = EditorSelection(location: location, length: length)
            guard !seen.contains(selection) else { continue }
            seen.insert(selection)
            clamped.append(selection.range)
        }

        let sorted = clamped.sorted {
            if $0.location == $1.location { return $0.length > $1.length }
            return $0.location < $1.location
        }
        var nonOverlapping: [NSRange] = []
        for range in sorted {
            if let last = nonOverlapping.last,
               range.location == last.location || range.location < NSMaxRange(last) {
                continue
            }
            nonOverlapping.append(range)
            if nonOverlapping.count == maximumSelectionCount { break }
        }
        return nonOverlapping
    }

    static func lineColumn(at location: Int, in text: NSString) -> (line: Int, column: Int) {
        let starts = lineStarts(in: text)
        return lineColumn(at: location, in: text, lineStarts: starts)
    }

    static func lineColumn(at location: Int, in text: NSString, lineStarts starts: [Int]) -> (line: Int, column: Int) {
        let safeLocation = min(max(0, location), text.length)
        var low = 0
        var high = starts.count - 1

        while low <= high {
            let mid = (low + high) / 2
            let nextStart = mid + 1 < starts.count ? starts[mid + 1] : text.length + 1
            if safeLocation < starts[mid] {
                high = mid - 1
            } else if safeLocation >= nextStart {
                low = mid + 1
            } else {
                let end = contentEndOfLine(mid, lineStarts: starts, text: text)
                return (mid, min(max(0, safeLocation - starts[mid]), max(0, end - starts[mid])))
            }
        }

        let line = max(0, starts.count - 1)
        let end = contentEndOfLine(line, lineStarts: starts, text: text)
        return (line, max(0, end - starts[line]))
    }

    static func location(line: Int, column: Int, in text: NSString) -> Int {
        let starts = lineStarts(in: text)
        return location(line: line, column: column, in: text, lineStarts: starts)
    }

    private static func location(line: Int, column: Int, in text: NSString, lineStarts starts: [Int]) -> Int {
        guard !starts.isEmpty else { return 0 }
        let safeLine = min(max(0, line), starts.count - 1)
        let lineStart = starts[safeLine]
        let lineEnd = contentEndOfLine(safeLine, lineStarts: starts, text: text)
        return min(lineStart + max(0, column), lineEnd)
    }

    static func addCaretVertically(
        direction: NativeEditorVerticalDirection,
        in text: String,
        selections: [NSRange]
    ) -> [NSRange] {
        let nsText = text as NSString
        let starts = lineStarts(in: nsText)
        let existing = normalizedRanges(selections, textLength: nsText.length)
        let additions = existing.compactMap { range -> NSRange? in
            let position = lineColumn(at: range.location, in: nsText, lineStarts: starts)
            let targetLine = direction == .up ? position.line - 1 : position.line + 1
            guard targetLine >= 0, targetLine < starts.count else { return nil }
            let targetLocation = location(line: targetLine, column: position.column, in: nsText, lineStarts: starts)
            return NSRange(location: targetLocation, length: 0)
        }
        return normalizedRanges(existing + additions, textLength: nsText.length)
    }

    static func togglingCaret(at location: Int, in text: String, selections: [NSRange]) -> [NSRange] {
        let textLength = (text as NSString).length
        let caret = NSRange(location: min(max(0, location), textLength), length: 0)
        let current = normalizedRanges(selections, textLength: textLength)

        if current.contains(caret) {
            let remaining = current.filter { $0 != caret }
            return remaining.isEmpty ? [caret] : normalizedRanges(remaining, textLength: textLength)
        }

        return normalizedRanges(current + [caret], textLength: textLength)
    }

    static func columnSelection(anchor: Int, target: Int, in text: String) -> [NSRange] {
        let nsText = text as NSString
        let starts = lineStarts(in: nsText)
        let anchorPosition = lineColumn(at: anchor, in: nsText, lineStarts: starts)
        let targetPosition = lineColumn(at: target, in: nsText, lineStarts: starts)
        let firstLine = min(anchorPosition.line, targetPosition.line)
        let lastLine = max(anchorPosition.line, targetPosition.line)
        let firstColumn = min(anchorPosition.column, targetPosition.column)
        let lastColumn = max(anchorPosition.column, targetPosition.column)

        let ranges = (firstLine...lastLine).map { line -> NSRange in
            let start = location(line: line, column: firstColumn, in: nsText, lineStarts: starts)
            let end = location(line: line, column: lastColumn, in: nsText, lineStarts: starts)
            return NSRange(location: start, length: max(0, end - start))
        }
        return normalizedRanges(ranges, textLength: nsText.length)
    }

    static func accessibilitySummary(in text: String, selections: [NSRange]) -> String? {
        let nsText = text as NSString
        let normalized = normalizedRanges(selections, textLength: nsText.length)
        guard normalized.count > 1 else { return nil }

        let carets = normalized.filter { $0.length == 0 }.count
        let ranges = normalized.count - carets
        let primary = normalized.first ?? NSRange(location: 0, length: 0)
        let primaryPosition = lineColumn(at: primary.location, in: nsText)
        let selectionDescription: String
        switch (carets, ranges) {
        case (let caretCount, 0):
            selectionDescription = countDescription(caretCount, singular: "caret", plural: "carets")
        case (0, let rangeCount):
            selectionDescription = countDescription(rangeCount, singular: "selection", plural: "selections")
        default:
            selectionDescription = [
                countDescription(carets, singular: "caret", plural: "carets"),
                countDescription(ranges, singular: "selection", plural: "selections")
            ].joined(separator: ", ")
        }

        let line = primaryPosition.line + 1
        let column = primaryPosition.column + 1
        return "\(selectionDescription), primary at line \(line), column \(column)"
    }

    static func extendColumnSelection(
        direction: NativeEditorVerticalDirection,
        in text: String,
        selections: [NSRange]
    ) -> [NSRange] {
        let nsText = text as NSString
        let current = normalizedRanges(selections, textLength: nsText.length)
        guard let first = current.first else { return [] }
        let starts = lineStarts(in: nsText)
        let firstPosition = lineColumn(at: first.location, in: nsText, lineStarts: starts)
        let firstEndPosition = lineColumn(at: NSMaxRange(first), in: nsText, lineStarts: starts)

        guard current.count > 1 else {
            let targetLine = direction == .up ? firstPosition.line - 1 : firstPosition.line + 1
            guard targetLine >= 0, targetLine < starts.count else { return current }
            let target = location(line: targetLine, column: firstPosition.column, in: nsText, lineStarts: starts)
            return columnSelection(anchor: first.location, target: target, in: text)
        }

        let lineNumbers = current.map { lineColumn(at: $0.location, in: nsText, lineStarts: starts).line }
        guard let minLine = lineNumbers.min(), let maxLine = lineNumbers.max() else { return current }
        let targetLine = direction == .up ? minLine - 1 : maxLine + 1
        guard targetLine >= 0, targetLine < starts.count else { return current }

        let firstColumn = min(firstPosition.column, firstEndPosition.column)
        let lastColumn = max(firstPosition.column, firstEndPosition.column)
        let allLines = direction == .up ? targetLine...maxLine : minLine...targetLine
        let ranges = allLines.map { line -> NSRange in
            let start = location(line: line, column: firstColumn, in: nsText, lineStarts: starts)
            let end = location(line: line, column: lastColumn, in: nsText, lineStarts: starts)
            return NSRange(location: start, length: max(0, end - start))
        }
        return normalizedRanges(ranges, textLength: nsText.length)
    }

    static func expandSelectionsToLines(in text: String, selections: [NSRange]) -> [NSRange] {
        let nsText = text as NSString
        let expanded = normalizedRanges(selections, textLength: nsText.length).map {
            nsText.lineRange(for: $0)
        }
        return normalizedRanges(expanded, textLength: nsText.length)
    }

    static func addNextOccurrence(in text: String, selections: [NSRange]) -> [NSRange] {
        let nsText = text as NSString
        let current = normalizedRanges(selections, textLength: nsText.length)
        guard let queryRange = queryRange(in: nsText, selections: current) else { return current }
        let query = nsText.substring(with: queryRange)

        if current.allSatisfy({ $0.length == 0 }) {
            return normalizedRanges([queryRange], textLength: nsText.length)
        }

        let searchStart = current.map(NSMaxRange).max() ?? NSMaxRange(queryRange)
        guard let next = nextOccurrence(of: query, in: nsText, after: searchStart, excluding: current) else {
            return current
        }
        return normalizedRanges(current + [next], textLength: nsText.length)
    }

    static func skipNextOccurrence(in text: String, selections: [NSRange]) -> [NSRange] {
        let nsText = text as NSString
        let current = normalizedRanges(selections, textLength: nsText.length)
        guard let queryRange = queryRange(in: nsText, selections: current) else { return current }
        let query = nsText.substring(with: queryRange)
        guard let skipped = current.last(where: { $0.length > 0 }) else {
            return addNextOccurrence(in: text, selections: current)
        }
        guard let next = nextOccurrence(of: query, in: nsText, after: NSMaxRange(skipped), excluding: current) else {
            return current
        }
        let kept = current.filter { $0 != skipped }
        return normalizedRanges(kept + [next], textLength: nsText.length)
    }

    static func allOccurrences(in text: String, selections: [NSRange]) -> [NSRange] {
        let nsText = text as NSString
        let current = normalizedRanges(selections, textLength: nsText.length)
        guard let queryRange = queryRange(in: nsText, selections: current) else { return current }
        let query = nsText.substring(with: queryRange)
        return normalizedRanges(occurrences(of: query, in: nsText), textLength: nsText.length)
    }

    static func replacementPlan(
        textLength: Int,
        selections: [NSRange],
        replacements: [String],
        endings: [(after: Int, selected: Int)] = []
    ) -> NativeEditorReplacementPlan? {
        let ranges = normalizedRanges(selections, textLength: textLength)
        guard !ranges.isEmpty, !replacements.isEmpty else { return nil }

        let replacementStrings: [String]
        if replacements.count == ranges.count {
            replacementStrings = replacements
        } else {
            replacementStrings = Array(repeating: replacements[0], count: ranges.count)
        }

        var delta = 0
        var resultingSelections: [NSRange] = []
        for (index, (range, replacement)) in zip(ranges, replacementStrings).enumerated() {
            let replacementLength = (replacement as NSString).length
            let ending = endings.indices.contains(index) ? endings[index] : (after: 0, selected: 0)
            let location = range.location + delta + replacementLength - ending.after - ending.selected
            resultingSelections.append(NSRange(location: location, length: ending.selected))
            delta += replacementLength - range.length
        }

        let operations = zip(ranges, replacementStrings).map {
            NativeEditorReplacement(range: $0.0, string: $0.1)
        }
        return NativeEditorReplacementPlan(
            operations: operations,
            resultingSelections: normalizedRanges(resultingSelections, textLength: textLength + delta)
        )
    }

    static func replacing(
        text: String,
        selections: [NSRange],
        replacements: [String]
    ) -> (text: String, selections: [NSRange]) {
        guard let plan = replacementPlan(textLength: text.utf16.count, selections: selections, replacements: replacements) else {
            return (text, selections)
        }
        let mutable = NSMutableString(string: text)
        for operation in plan.operations.sorted(by: { $0.range.location > $1.range.location }) {
            mutable.replaceCharacters(in: operation.range, with: operation.string)
        }
        return (mutable as String, plan.resultingSelections)
    }

    static func deletionRanges(
        in text: String,
        selections: [NSRange],
        direction: NativeEditorDeleteDirection
    ) -> [NSRange] {
        let nsText = text as NSString
        let current = normalizedRanges(selections, textLength: nsText.length)
        if current.contains(where: { $0.length > 0 }) {
            return current
        }

        let ranges = current.map { range -> NSRange in
            switch direction {
            case .backward:
                guard range.location > 0 else { return range }
                return nsText.rangeOfComposedCharacterSequence(at: range.location - 1)
            case .forward:
                guard range.location < nsText.length else { return range }
                return nsText.rangeOfComposedCharacterSequence(at: range.location)
            }
        }
        return normalizedRanges(ranges, textLength: nsText.length)
    }

    private static func queryRange(in text: NSString, selections: [NSRange]) -> NSRange? {
        if let selected = selections.first(where: { $0.length > 0 }) {
            return selected
        }
        guard let primary = selections.first else { return nil }
        return wordRange(in: text, at: primary.location)
    }

    private static func wordRange(in text: NSString, at location: Int) -> NSRange? {
        guard text.length > 0 else { return nil }
        let identifierCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_"))
        var probe = min(max(0, location), text.length - 1)
        if !isIdentifierCharacter(in: text, at: probe, allowed: identifierCharacters),
           probe > 0,
           isIdentifierCharacter(in: text, at: probe - 1, allowed: identifierCharacters) {
            probe -= 1
        }
        guard isIdentifierCharacter(in: text, at: probe, allowed: identifierCharacters) else { return nil }

        var start = probe
        while start > 0,
              isIdentifierCharacter(in: text, at: start - 1, allowed: identifierCharacters) {
            start -= 1
        }

        var end = probe + 1
        while end < text.length,
              isIdentifierCharacter(in: text, at: end, allowed: identifierCharacters) {
            end += 1
        }

        return NSRange(location: start, length: end - start)
    }

    private static func isIdentifierCharacter(in text: NSString, at location: Int, allowed: CharacterSet) -> Bool {
        guard location >= 0,
              location < text.length,
              let scalar = UnicodeScalar(text.character(at: location)) else {
            return false
        }
        return allowed.contains(scalar)
    }

    private static func countDescription(_ count: Int, singular: String, plural: String) -> String {
        "\(count) \(count == 1 ? singular : plural)"
    }

    private static func nextOccurrence(
        of query: String,
        in text: NSString,
        after location: Int,
        excluding selections: [NSRange]
    ) -> NSRange? {
        let matches = occurrences(of: query, in: text)
        guard !matches.isEmpty else { return nil }
        return matches.first { $0.location >= location && !selections.contains($0) }
            ?? matches.first { !selections.contains($0) }
    }

    private static func occurrences(of query: String, in text: NSString) -> [NSRange] {
        guard !query.isEmpty, text.length > 0 else { return [] }
        var matches: [NSRange] = []
        var searchRange = NSRange(location: 0, length: text.length)
        while searchRange.length > 0 {
            let match = text.range(of: query, options: [], range: searchRange)
            guard match.location != NSNotFound else { break }
            matches.append(match)
            let nextLocation = NSMaxRange(match)
            guard nextLocation <= text.length else { break }
            searchRange = NSRange(location: nextLocation, length: text.length - nextLocation)
        }
        return matches
    }

    /// UTF-16 offsets of every line start: the unit NSTextView, NSRange, and LSP all count in.
    static func lineStarts(in text: NSString) -> [Int] {
        [0] + offsetsAfterNewlines(in: text, range: NSRange(location: 0, length: text.length))
    }

    /// The offset just past each newline in `range`, read a block at a time.
    static func offsetsAfterNewlines(in text: NSString, range: NSRange) -> [Int] {
        var offsets: [Int] = []
        var buffer = [unichar](repeating: 0, count: min(4096, range.length))
        var location = range.location
        while location < NSMaxRange(range) {
            let count = min(buffer.count, NSMaxRange(range) - location)
            text.getCharacters(&buffer, range: NSRange(location: location, length: count))
            for index in 0..<count where buffer[index] == 0x0A {
                offsets.append(location + index + 1)
            }
            location += count
        }
        return offsets
    }

    static func contentEndOfLine(_ line: Int, lineStarts: [Int], text: NSString) -> Int {
        let start = lineStarts[line]
        let nextStart = line + 1 < lineStarts.count ? lineStarts[line + 1] : text.length
        var end = nextStart
        if end > start, text.character(at: end - 1) == 0x0A {
            end -= 1
        }
        if end > start, text.character(at: end - 1) == 0x0D {
            end -= 1
        }
        return end
    }
}

extension NSTextView {
    /// Start of every line: the coordinator's maintained index in the editor, a
    /// scan in any other text view.
    var burinLineStarts: [Int] {
        if let coordinator = (self as? NativeEditorTextView)?.editorCoordinator,
           coordinator.textView === self {
            return coordinator.currentLineStarts
        }
        return NativeEditorSelectionEngine.lineStarts(in: string as NSString)
    }

    var burinSelectedRanges: [NSRange] {
        let ranges = (self as? NativeEditorTextView)?.selectionsWithCarets ?? selectedRanges.map(\.rangeValue)
        return ranges.isEmpty ? [selectedRange()] : ranges
    }

    /// No selection ends inside an emoji or an accented letter: typing there would tear it apart.
    func setBurinSelectedRanges(_ ranges: [NSRange]) {
        let text = string as NSString
        func whole(_ place: Int) -> Int {
            place > 0 && place < text.length ? text.rangeOfComposedCharacterSequence(at: place).location : place
        }
        let inText = NativeEditorSelectionEngine.normalizedRanges(ranges, textLength: text.length)
        let normalized = NativeEditorSelectionEngine.normalizedRanges(
            inText.map { NSRange(location: whole($0.location), length: whole(NSMaxRange($0)) - whole($0.location)) },
            textLength: text.length
        )
        let selections = normalized.isEmpty ? [NSRange(location: 0, length: 0)] : normalized
        if let editor = self as? NativeEditorTextView { return editor.select(selections) }
        setSelectedRanges(selections.map(NSValue.init(range:)), affinity: .downstream, stillSelecting: false)
    }
}
