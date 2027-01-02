//
//  EditorLineIndex.swift
//  burin
//
//  Where every line of the open text starts, plus a native-string copy of that
//  text. The editor's coordinator feeds it each text-storage edit; the gutter,
//  line count, sticky headers and minimap read it instead of rescanning.
//

import AppKit
import os

private let lineIndexLogger = Logger(subsystem: "com.burin.code", category: "EditorLineIndex")

@MainActor
final class EditorLineIndex {
    /// UTF-16 offset of each line start. Always begins with 0.
    private(set) var starts: [Int] = [0]
    /// UTF-16 length of the text `starts` describes.
    private(set) var length = 0
    /// Counts the edits applied, so readers can tell whether text changed.
    private(set) var revision = 0

    private var lineChange: (line: Int, delta: Int)?
    private var editsSinceTaken = 0
    /// How often `text(of:)` had to convert the whole text.
    private(set) var fullReads = 0

    private var copy: EditorTextCopy?
    /// The `revision` that `copy` holds.
    private var copyRevision = -1
    private weak var storage: NSTextStorage?

    func rebuild(from text: NSString) {
        lineChange = nil
        editsSinceTaken += 2
        starts = NativeEditorSelectionEngine.lineStarts(in: text)
        length = text.length
        revision += 1
    }

    /// Applies one text-storage edit: `editedRange` is in the new `text`, and
    /// the text it replaced was `delta` units shorter.
    func applyEdit(editedRange: NSRange, changeInLength delta: Int, in text: NSString) {
        let editStart = editedRange.location
        let oldEnd = NSMaxRange(editedRange) - delta
        // A line starts just after its newline, so newlines in
        // editStart..<oldEnd own the starts in (editStart, oldEnd].
        let lower = firstLine(startingAfter: editStart)
        let upper = firstLine(startingAfter: oldEnd)
        let inserted = NativeEditorSelectionEngine.offsetsAfterNewlines(in: text, range: editedRange)
        let isCopyCurrent = copyRevision == revision && copy?.replace(
            editStart..<oldEnd, lineStart: starts[lower - 1], lines: lower..<upper, with: editedRange, in: text
        ) == true
        starts.replaceSubrange(lower..<upper, with: inserted)
        lineChange = (lower - 1, inserted.count - (upper - lower))
        editsSinceTaken += 1
        if delta != 0 {
            for index in (lower + inserted.count)..<starts.count {
                starts[index] += delta
            }
        }
        length = text.length
        revision += 1
        if isCopyCurrent { copyRevision = revision }
    }

    /// The storage's text as a native Swift string, converted in full once and
    /// then kept current by `applyEdit`.
    func text(of storage: NSTextStorage) -> String {
        self.storage = storage
        if let copy, copyRevision == revision {
            if copy.length == storage.length { return copy.string }
            // Expected inside an open batch of edits, which is reported later.
            if storage.editedMask.isEmpty {
                lineIndexLogger.error("The editor's text copy missed an edit; reading the text again")
            }
        }
        let copy = EditorTextCopy(storage.mutableString)
        fullReads += 1
        self.copy = copy
        copyRevision = copy.length == length ? revision : -1
        return copy.string
    }

    /// Reads the whole text again and returns it if the copy kept edit by edit
    /// had drifted from it. Too slow for a key; for use before a save. Returns
    /// nil when `documentText` is not what the copy holds.
    func correction(of documentText: String) -> String? {
        guard let storage, let copy, copyRevision == revision, copy.string == documentText else { return nil }
        let actual = EditorTextCopy(storage.mutableString)
        guard !copy.isIdentical(to: actual) else { return nil }
        lineIndexLogger.fault("The editor's text copy did not match the text on screen; corrected before saving")
        rebuild(from: storage.mutableString)
        self.copy = actual
        copyRevision = revision
        return actual.string
    }

    /// The first line touched since the last call and how many lines were added
    /// or removed there, or nil unless exactly one edit was made.
    func takeLineChange() -> (line: Int, delta: Int)? {
        defer { editsSinceTaken = 0 }
        return editsSinceTaken == 1 ? lineChange : nil
    }

    /// Line starts of `text`: the maintained index when `text` is what the
    /// editor holds, otherwise a scan (the model changed and the editor has
    /// not caught up).
    func starts(for text: String) -> [Int] {
        if copyRevision == revision, text == copy?.string { return starts }
        return NativeEditorSelectionEngine.lineStarts(in: text as NSString)
    }

    /// The line `offset` is on, counted from 0.
    func line(at offset: Int) -> Int { firstLine(startingAfter: offset) - 1 }

    /// How many lines start before `offset`.
    func lineCount(startingBefore offset: Int) -> Int {
        firstLine(startingAfter: offset - 1)
    }

    private func firstLine(startingAfter offset: Int) -> Int {
        var low = 0
        var high = starts.count
        while low < high {
            let mid = (low + high) / 2
            if starts[mid] > offset { high = mid } else { low = mid + 1 }
        }
        return low
    }
}

/// Lines hidden by collapsed folds, and the conversion between a line and the
/// row it is on when hidden lines take no space. All values are 0-based.
struct FoldedLineRanges {
    /// Sorted, with overlapping and nested folds merged.
    private var hidden: [Range<Int>] = []

    init(_ ranges: [Range<Int>]) {
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) where !range.isEmpty {
            if let last = hidden.last, range.lowerBound <= last.upperBound {
                hidden[hidden.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                hidden.append(range)
            }
        }
    }

    /// The number of rows above `line`.
    func row(ofLine line: Int) -> Int {
        hidden.reduce(line) { $0 - max(0, min($1.upperBound, line) - $1.lowerBound) }
    }

    /// The line a fold that hides `line` starts on, which stays on screen.
    func start(ofFoldHiding line: Int) -> Int? {
        hidden.first { $0.contains(line) }.map { max(0, $0.lowerBound - 1) }
    }

    func line(atRow row: Int) -> Int {
        var line = row
        for range in hidden {
            guard range.lowerBound <= line else { break }
            line += range.count
        }
        return line
    }
}
