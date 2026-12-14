import Foundation

/// Native matching and replacement shared by inline and project search.
struct SearchPattern {
    private enum Matcher {
        case literal(String, String.CompareOptions)
        case expression(NSRegularExpression, expandsTemplates: Bool)
    }
    private let matcher: Matcher

    init?(query: String, caseSensitive: Bool, regex: Bool, wholeWord: Bool) {
        guard !query.isEmpty else { return nil }
        if regex || wholeWord {
            let pattern = regex ? query : "\\b" + NSRegularExpression.escapedPattern(for: query) + "\\b"
            guard let compiled = try? NSRegularExpression(
                pattern: pattern, options: caseSensitive ? [] : [.caseInsensitive]
            ) else { return nil }
            matcher = .expression(compiled, expandsTemplates: regex)
        } else {
            matcher = .literal(query, caseSensitive ? [] : [.caseInsensitive])
        }
    }

    func firstRange(in text: String) -> Range<String.Index>? {
        switch matcher {
        case .expression(let expression, _):
            return expression.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text))
                .flatMap { Range($0.range, in: text) }
        case .literal(let query, let options):
            return text.range(of: query, options: options)
        }
    }

    func ranges(in text: String) -> [Range<String.Index>] {
        switch matcher {
        case .expression(let expression, _):
            return expression.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text))
                .compactMap { Range($0.range, in: text) }
        case .literal(let query, let options):
            var found: [Range<String.Index>] = []
            var remaining = text.startIndex..<text.endIndex
            while let range = text.range(of: query, options: options, range: remaining) {
                found.append(range)
                remaining = range.upperBound..<text.endIndex
            }
            return found
        }
    }

    func replacing(_ text: String, with replacement: String, at index: Int? = nil) -> String {
        let replacements: [(NSRange, String)]
        switch matcher {
        case .expression(let expression, let expandsTemplates):
            replacements = expression.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text))
                .map { ($0.range, expandsTemplates
                    ? expression.replacementString(for: $0, in: text, offset: 0, template: replacement)
                    : replacement) }
        case .literal:
            replacements = ranges(in: text).map { (NSRange($0, in: text), replacement) }
        }
        let updated = NSMutableString(string: text)
        for (offset, item) in replacements.enumerated().reversed() where index == nil || index == offset {
            updated.replaceCharacters(in: item.0, with: item.1)
        }
        return updated as String
    }
}
