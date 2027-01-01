//
//  EditorTextCopy.swift
//  burin
//
//  The open text as a native Swift string, kept current one edit at a time.
//

import AppKit

/// `NSTextStorage.string` is a bridged UTF-16 object, on which Swift's string
/// operations are many times slower than on a native string. Converting the
/// whole text on every key is slow too, so an edit converts only what it
/// inserted. The string holds UTF-8; the storage counts UTF-16 units.
struct EditorTextCopy {
    private(set) var string: String
    /// UTF-16 length, counted from the edits applied rather than read back, so
    /// a missed edit shows up as a difference from the storage's length.
    private(set) var length: Int
    /// UTF-8 offset of each line start. Finding a UTF-16 offset in a string
    /// that is not all ASCII would otherwise scan from its beginning.
    private var byteStarts: [Int]

    init(_ text: NSString) {
        string = Self.nativeString(from: text, range: NSRange(location: 0, length: text.length))
        length = text.length
        byteStarts = [0] + Self.offsetsAfterNewlines(in: string)
    }

    /// Replaces the UTF-16 range `old` with `new`, a range of the edited
    /// `text`. `lineStart` is where the line holding the edit begins, and
    /// `lines` are the line starts the edit removes. Returns false, changing
    /// nothing, when the edit parts or joins the halves of a surrogate pair.
    mutating func replace(
        _ old: Range<Int>, lineStart: Int, lines: Range<Int>, with new: NSRange, in text: NSString
    ) -> Bool {
        for end in [new.location, NSMaxRange(new)] where end > 0 {
            if UTF16.isLeadSurrogate(text.character(at: end - 1)) { return false }
        }
        guard lines.lowerBound > 0, lines.upperBound <= byteStarts.count else { return false }
        let isASCII = string.utf8.count == length
        let start = isASCII
            ? old.lowerBound
            : byteStarts[lines.lowerBound - 1] + Self.byteCount(of: text, range: NSRange(lineStart..<old.lowerBound))
        guard let removed = isASCII ? old.count : Self.byteCount(of: string, from: start, units: old.count),
              start + removed <= string.utf8.count
        else { return false }

        let inserted = Self.nativeString(from: text, range: new)
        let bytes = string.utf8
        let lower = bytes.index(bytes.startIndex, offsetBy: start)
        string.replaceSubrange(lower..<bytes.index(lower, offsetBy: removed), with: inserted)
        length += new.length - old.count

        let starts = Self.offsetsAfterNewlines(in: inserted).map { start + $0 }
        byteStarts.replaceSubrange(lines, with: starts)
        let delta = inserted.utf8.count - removed
        if delta != 0 {
            for index in (lines.lowerBound + starts.count)..<byteStarts.count {
                byteStarts[index] += delta
            }
        }
        return true
    }

    /// Whether both hold the same bytes. `==` on strings also accepts two
    /// spellings of one character.
    func isIdentical(to other: EditorTextCopy) -> Bool {
        string.utf8.elementsEqual(other.string.utf8) && byteStarts == other.byteStarts && length == other.length
    }

    // MARK: - Counting

    private static func offsetsAfterNewlines(in string: String) -> [Int] {
        string.utf8.withContiguousStorageIfAvailable { bytes in
            var offsets: [Int] = []
            for index in bytes.indices where bytes[index] == 0x0A { offsets.append(index + 1) }
            return offsets
        } ?? []
    }

    /// UTF-8 bytes that `range` of `text` takes up.
    private static func byteCount(of text: NSString, range: NSRange) -> Int {
        nativeString(from: text, range: range).utf8.count
    }

    /// UTF-8 bytes that `units` UTF-16 units take up from byte `start`, or nil
    /// when they end inside a character or past the end.
    private static func byteCount(of string: String, from start: Int, units: Int) -> Int? {
        let count = string.utf8.withContiguousStorageIfAvailable { bytes -> Int? in
            var index = start
            var remaining = units
            while remaining > 0 {
                guard index < bytes.count else { return nil }
                switch bytes[index] {
                case ..<0x80: index += 1
                case ..<0xE0: index += 2
                case ..<0xF0: index += 3
                default:
                    index += 4
                    remaining -= 1
                }
                remaining -= 1
            }
            return remaining == 0 ? index - start : nil
        }
        return count ?? nil
    }

    // MARK: - Conversion

    /// `String(decoding:as: UTF16.self)` runs an unspecialized loop on macOS 26,
    /// tens of milliseconds for a 50,000-line file. This loop is compiled here.
    /// Half a surrogate pair is no character, and reads as U+FFFD.
    private static func nativeString(from text: NSString, range: NSRange) -> String {
        guard range.length > 0 else { return "" }
        let units = [unichar](unsafeUninitializedCapacity: range.length) { buffer, initialized in
            if let base = buffer.baseAddress { text.getCharacters(base, range: range) }
            initialized = range.length
        }
        return units.withUnsafeBufferPointer { units in
            var capacity = 0
            for unit in units { capacity += unit < 0x80 ? 1 : unit < 0x800 ? 2 : 3 }
            return String(unsafeUninitializedCapacity: capacity) { bytes in
                var written = 0
                func write(_ byte: UInt32) {
                    bytes[written] = UInt8(truncatingIfNeeded: byte)
                    written += 1
                }
                var index = 0
                while index < units.count {
                    let unit = units[index]
                    index += 1
                    var scalar = UInt32(unit)
                    if unit & 0xF800 == 0xD800 {
                        if UTF16.isLeadSurrogate(unit), index < units.count, UTF16.isTrailSurrogate(units[index]) {
                            scalar = 0x10000 + ((scalar & 0x3FF) << 10 | UInt32(units[index]) & 0x3FF)
                            index += 1
                        } else {
                            scalar = 0xFFFD
                        }
                    }
                    if scalar < 0x80 {
                        write(scalar)
                    } else if scalar < 0x800 {
                        write(0xC0 | scalar >> 6)
                        write(0x80 | scalar & 0x3F)
                    } else if scalar < 0x10000 {
                        write(0xE0 | scalar >> 12)
                        write(0x80 | scalar >> 6 & 0x3F)
                        write(0x80 | scalar & 0x3F)
                    } else {
                        write(0xF0 | scalar >> 18)
                        write(0x80 | scalar >> 12 & 0x3F)
                        write(0x80 | scalar >> 6 & 0x3F)
                        write(0x80 | scalar & 0x3F)
                    }
                }
                return written
            }
        }
    }
}
