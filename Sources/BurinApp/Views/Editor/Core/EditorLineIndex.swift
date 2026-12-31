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

    /// Whether the document last took its text from this editor. Another pane
    /// showing the same file, or a reload, makes it false.
    var isDocumentSource = false
    /// How often `text(of:)` had to convert the whole text.
    private(set) var fullReads = 0

    private var copy: EditorTextCopy?
    /// The `revision` that `copy` holds.
    private var copyRevision = -1
    private weak var storage: NSTextStorage?

    func rebuild(from text: NSString) {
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
    /// nil when `documentText` did not come from this editor's copy.
    func correction(of documentText: String) -> String? {
        guard isDocumentSource, let storage, let copy, copyRevision == revision, copy.string == documentText else { return nil }
        let actual = EditorTextCopy(storage.mutableString)
        guard !copy.isIdentical(to: actual) else { return nil }
        lineIndexLogger.fault("The editor's text copy did not match the text on screen; corrected before saving")
        rebuild(from: storage.mutableString)
        self.copy = actual
        copyRevision = revision
        return actual.string
    }

    /// Line starts of `text`: the maintained index when `text` is what the
    /// editor holds, otherwise a scan (the model changed and the editor has
    /// not caught up).
    func starts(for text: String) -> [Int] {
        if copyRevision == revision, text == copy?.string { return starts }
        return NativeEditorSelectionEngine.lineStarts(in: text as NSString)
    }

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

    func line(atRow row: Int) -> Int {
        var line = row
        for range in hidden {
            guard range.lowerBound <= line else { break }
            line += range.count
        }
        return line
    }
}
