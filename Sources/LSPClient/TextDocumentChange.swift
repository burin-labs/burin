import Foundation
import LanguageServerProtocol

extension String {
    /// Whether two texts are the same bytes. `==` also calls an accented letter
    /// equal to the letter followed by its accent, which a file, a server and an
    /// undo step do not.
    public func isSameText(as other: String) -> Bool {
        var one = self
        var other = other
        return one.withUTF8 { one in
            other.withUTF8 { other in
                guard one.count == other.count, let start = one.baseAddress, let otherStart = other.baseAddress
                else { return one.count == other.count }
                return start == otherStart || memcmp(start, otherStart, one.count) == 0
            }
        }
    }
}

/// The one stretch in which two texts differ, in UTF-8 offsets. It never parts a
/// character, or a CR from its LF.
public struct TextDifference {
    let start: Int
    let oldEnd: Int
    let newEnd: Int

    init?(from old: UnsafeBufferPointer<UInt8>, to new: UnsafeBufferPointer<UInt8>) {
        let shorter = min(old.count, new.count)
        var start = 0
        while start < shorter, old[start] == new[start] { start += 1 }
        guard start < max(old.count, new.count) else { return nil }
        var tail = 0
        while tail < shorter - start, old[old.count - 1 - tail] == new[new.count - 1 - tail] { tail += 1 }

        while start > 0, Self.isInside(old, start) || Self.isInside(new, start) { start -= 1 }
        while tail > 0, Self.isInside(old, old.count - tail) || Self.isInside(new, new.count - tail) { tail -= 1 }
        self.start = start
        oldEnd = old.count - tail
        newEnd = new.count - tail
    }

    /// The replacement to make in `old`, in UTF-16 units, or nil if they are equal.
    public static func replacement(from old: String, to new: String) -> (range: NSRange, text: String)? {
        var old = old
        var new = new
        return old.withUTF8 { old in
            new.withUTF8 { new in
                guard let difference = TextDifference(from: old, to: new) else { return nil }
                let location = utf16Length(old[..<difference.start])
                let length = utf16Length(old[difference.start..<difference.oldEnd])
                return (NSRange(location: location, length: length),
                        String(decoding: new[difference.start..<difference.newEnd], as: UTF8.self))
            }
        }
    }

    private static func utf16Length(_ text: Slice<UnsafeBufferPointer<UInt8>>) -> Int {
        text.reduce(into: 0) { $0 += $1 & 0xC0 == 0x80 ? 0 : ($1 >= 0xF0 ? 2 : 1) }
    }

    private static func isInside(_ text: UnsafeBufferPointer<UInt8>, _ index: Int) -> Bool {
        guard index > 0, index < text.count else { return false }
        return text[index] & 0xC0 == 0x80 || (text[index] == 0x0A && text[index - 1] == 0x0D)
    }
}

/// The one edit that turns the text a server has into the current text.
///
/// Comparing the two texts, rather than collecting edits as they are made,
/// keeps the message right by construction however many edits it covers.
enum TextDocumentChange {
    private typealias Edit = (range: Range<Position>, text: String)

    /// Falls back to the full text when a position could mean different things
    /// to different servers.
    static func event(from old: String, to new: String) -> TextDocumentContentChangeEvent {
        var old = old
        var new = new
        let change = old.withUTF8 { old -> Edit? in
            new.withUTF8 { new -> Edit? in edit(from: old, to: new) }
        }
        guard let change else { return TextDocumentContentChangeEvent(text: new) }
        return TextDocumentContentChangeEvent(range: change.range, text: change.text)
    }

    private static func edit(
        from old: UnsafeBufferPointer<UInt8>, to new: UnsafeBufferPointer<UInt8>
    ) -> Edit? {
        // Equal texts are sent whole: the caller wants the server to look again.
        guard let difference = TextDifference(from: old, to: new) else { return nil }
        guard let from = advance(Position(line: 0, utf16index: 0), over: old, 0..<difference.start),
              let to = advance(from, over: old, difference.start..<difference.oldEnd)
        else { return nil }
        return (from..<to, String(decoding: new[difference.start..<difference.newEnd], as: UTF8.self))
    }

    /// Nil for a CR on its own, which some servers count as a line end.
    private static func advance(
        _ position: Position, over text: UnsafeBufferPointer<UInt8>, _ range: Range<Int>
    ) -> Position? {
        var line = position.line
        var column = position.utf16index
        for index in range {
            let byte = text[index]
            if byte == 0x0A {
                line += 1
                column = 0
            } else if byte == 0x0D, index + 1 == text.count || text[index + 1] != 0x0A {
                return nil
            } else if byte & 0xC0 != 0x80 {
                column += byte >= 0xF0 ? 2 : 1
            }
        }
        return Position(line: line, utf16index: column)
    }
}
