import Foundation

extension NSString {
    /// Returns the range of the identifier-like word surrounding the given character index.
    /// Word characters are alphanumerics and underscores — the typical token boundary for
    /// code identifiers. Returns a zero-length range at NSNotFound if the index isn't inside a word.
    func rangeOfWord(at index: Int) -> NSRange {
        guard index >= 0, index < length else {
            return NSRange(location: NSNotFound, length: 0)
        }

        let identifierChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_"))

        // Check that the character at `index` is itself a word character.
        let ch = character(at: index)
        guard let scalar = Unicode.Scalar(ch), identifierChars.contains(scalar) else {
            return NSRange(location: NSNotFound, length: 0)
        }

        var start = index
        while start > 0 {
            let prev = start - 1
            let prevCh = character(at: prev)
            guard let s = Unicode.Scalar(prevCh), identifierChars.contains(s) else { break }
            start = prev
        }

        var end = index + 1
        while end < length {
            let endCh = character(at: end)
            guard let s = Unicode.Scalar(endCh), identifierChars.contains(s) else { break }
            end += 1
        }

        return NSRange(location: start, length: end - start)
    }
}
