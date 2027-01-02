import Foundation

/// The second bracket or quote of a pair, for code. Reads the caret's line only.
struct BracketPairs {
    let language: String
    let commentPrefix: String

    struct Edit {
        var range: NSRange
        var text: String
        /// What follows the caret, or the selection that stays, in `text`.
        var after = 0
        var selected = 0
    }

    private static let pairs: [Character: Character] = ["(": ")", "[": "]", "{": "}", "\"": "\"", "'": "'", "`": "`"]
    static let keys = Set(pairs.keys).union(pairs.values)

    /// Nil when the key types just itself.
    func typing(_ key: Character, over selection: NSRange, in text: NSString) -> Edit? {
        let close = Self.pairs[key]
        if selection.length > 0 {
            return close.map { Edit(range: selection, text: "\(key)\(text.substring(with: selection))\($0)", after: 1, selected: selection.length) }
        }
        guard let (before, after) = Self.line(at: selection.location, in: text) else { return nil }
        let isQuote = close == key
        let isInString = Self.endsInString(before)
        let needsClosing = Self.pairs.first { $0.value == key }.map { pair in
            (before + after).reduce(0) { $0 + ($1 == pair.key ? 1 : $1 == key ? -1 : 0) } > 0
        } ?? true
        if after.first == key, isQuote ? isInString : !needsClosing {
            return Edit(range: NSRange(location: selection.location, length: 1), text: String(key))
        }
        guard let close, after.first.map({ $0.isWhitespace || Self.pairs.values.contains($0) }) ?? true else { return nil }
        if isQuote {
            let isAfterWord = before.last.map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == key } ?? false
            let isInComment = !commentPrefix.isEmpty && before.contains(commentPrefix)
            // In Rust a single quote mostly starts a lifetime.
            if isAfterWord || isInString || isInComment || key == "'" && language == "rust" { return nil }
        }
        return Edit(range: selection, text: "\(key)\(close)", after: 1)
    }

    /// Deleting between an empty pair takes both.
    static func emptyPair(around caret: Int, in text: NSString) -> NSRange? {
        guard caret > 0, caret < text.length else { return nil }
        let pair = NSRange(location: caret - 1, length: 2)
        let both = text.substring(with: pair)
        guard both.count == 2, let open = both.first, pairs[open] == both.last else { return nil }
        return pair
    }

    /// Nil for a line so long, as in a minified file, that reading it would hold up typing.
    private static func line(at caret: Int, in text: NSString) -> (before: String, after: String)? {
        let line = text.lineRange(for: NSRange(location: caret, length: 0))
        guard line.length <= 10000 else { return nil }
        let after = text.substring(with: NSRange(location: caret, length: NSMaxRange(line) - caret))
        return (text.substring(with: NSRange(location: line.location, length: caret - line.location)), after)
    }

    private static func endsInString(_ text: String) -> Bool {
        var quote: Character?
        var isEscaped = false
        for character in text {
            if isEscaped { isEscaped = false } else if character == "\\" { isEscaped = true } else if let open = quote {
                if character == open { quote = nil }
            } else if pairs[character] == character { quote = character }
        }
        return quote != nil
    }
}
