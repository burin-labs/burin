//
//  EditorLineIndex.swift
//  burin
//
//  Where every line of the open text starts, plus a native-string copy of that
//  text. The editor's coordinator feeds it each text-storage edit; the gutter,
//  line count, sticky headers and minimap read it instead of rescanning.
//

import AppKit

@MainActor
final class EditorLineIndex {
    /// UTF-16 offset of each line start. Always begins with 0.
    private(set) var starts: [Int] = [0]
    /// UTF-16 length of the text `starts` describes.
    private(set) var length = 0
    /// Counts the edits applied, so readers can tell whether text changed.
    private(set) var revision = 0

    private var snapshot = ""
    private var snapshotRevision = 0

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
        starts.replaceSubrange(lower..<upper, with: inserted)
        if delta != 0 {
            for index in (lower + inserted.count)..<starts.count {
                starts[index] += delta
            }
        }
        length = text.length
        revision += 1
    }

    /// The storage's text as a native Swift string, converted once per edit.
    /// `NSTextStorage.string` is a bridged UTF-16 object, on which Swift's
    /// string operations are many times slower. Copying the units out in one
    /// block is about ten times faster than `makeContiguousUTF8()`.
    func text(of storage: NSTextStorage) -> String {
        if snapshotRevision != revision {
            let count = storage.length
            let units = [unichar](unsafeUninitializedCapacity: count) { buffer, initialized in
                if let base = buffer.baseAddress, count > 0 {
                    storage.mutableString.getCharacters(base, range: NSRange(location: 0, length: count))
                }
                initialized = count
            }
            snapshot = String(decoding: units, as: UTF16.self)
            snapshotRevision = revision
        }
        return snapshot
    }

    /// Line starts of `text`: the maintained index when `text` is what the
    /// editor holds, otherwise a scan (the model changed and the editor has
    /// not caught up).
    func starts(for text: String) -> [Int] {
        if snapshotRevision == revision, text == snapshot { return starts }
        return NativeEditorSelectionEngine.lineStarts(in: text as NSString)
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
