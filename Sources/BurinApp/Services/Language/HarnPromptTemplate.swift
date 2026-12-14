//
//  HarnPromptTemplate.swift
//  burin
//
//  Lexical model for `.harn.prompt` templates: the vocabulary the Harn template
//  engine accepts, and a scanner that splits a prompt into Markdown body text
//  and template constructs. Syntax highlighting and code folding both read the
//  scanner, so they cannot disagree about where a directive begins or ends.
//

import Foundation

/// The Harn prompt-template vocabulary.
///
/// The engine in the `harn` repository owns these lists — `template/parser.rs`
/// for directives, `template/expr_parser.rs` for expression keywords, and
/// `template/filters.rs` for filter names. This is the single copy on the Burin
/// side; update it here when the engine gains syntax.
enum HarnPromptTemplate {
    /// Statement keywords that may lead a `{{ ... }}` directive body.
    static let directiveKeywords: Set<String> = [
        "if", "elif", "else", "end", "for", "in",
        "include", "with", "section", "endsection", "raw", "endraw"
    ]

    /// Words the expression grammar reserves inside a directive body.
    static let expressionKeywords: Set<String> = [
        "and", "or", "not", "true", "false", "nil"
    ]

    /// Filters callable after `|`.
    static let filterNames: Set<String> = [
        "capitalize", "default", "escape_md", "first", "indent", "join", "json",
        "last", "length", "lines", "lower", "replace", "reverse", "title",
        "trim", "upper"
    ]

    /// Directives that open a foldable block, mapped to the directive that
    /// closes each one. `if` and `for` share the closer `end`, so pairing an
    /// opener with its closer needs a nesting stack, not a keyword match.
    static let blockOpeners: [String: String] = [
        "if": "end",
        "for": "end",
        "section": "endsection"
    ]

    static let blockClosers: Set<String> = Set(blockOpeners.values)

    static func isKeyword(_ word: String) -> Bool {
        directiveKeywords.contains(word) || expressionKeywords.contains(word)
    }
}

/// One lexical piece of a prompt template. Concatenating every segment's `text`
/// in order reproduces the source exactly.
struct HarnPromptSegment: Equatable {
    enum Kind: Equatable {
        /// Markdown body text — everything outside a template construct.
        case markdown
        /// `{{# ... #}}`
        case comment
        /// `{{ raw }}`
        case rawOpen
        /// The verbatim body of a raw block. The engine does not parse it.
        case rawBody
        /// `{{ endraw }}`
        case rawClose
        /// `{{ ... }}`, delimiters included. `keyword` is the body's first word,
        /// or "" when the body is empty.
        case directive(keyword: String)
    }

    let kind: Kind
    let text: String
    /// 0-based line span, inclusive at both ends.
    let lineRange: ClosedRange<Int>
}

enum HarnPromptTemplateScanner {
    static func scan(_ source: String) -> [HarnPromptSegment] {
        var scan = TemplateScan(chars: Array(source))
        // swiftlint:disable:next core_process_launch
        scan.run()
        return scan.segments
    }
}

/// A construct the scanner recognised, as the segments it expands into.
private typealias ScannedPiece = (kind: HarnPromptSegment.Kind, range: Range<Int>)

private struct TemplateScan {
    let chars: [Character]
    var segments: [HarnPromptSegment] = []
    private var line = 0

    init(chars: [Character]) {
        self.chars = chars
    }

    mutating func run() {
        var textStart = 0
        var index = 0
        while index < chars.count {
            guard isDirectiveOpen(at: index), let pieces = scanConstruct(at: index) else {
                index += 1
                continue
            }
            emit(.markdown, textStart..<index)
            for piece in pieces {
                emit(piece.kind, piece.range)
            }
            index = pieces.last?.range.upperBound ?? index + 1
            textStart = index
        }
        emit(.markdown, textStart..<chars.count)
    }

    private mutating func emit(_ kind: HarnPromptSegment.Kind, _ range: Range<Int>) {
        guard !range.isEmpty else { return }
        let text = String(chars[range])
        let newlines = text.reduce(0) { $1 == "\n" ? $0 + 1 : $0 }
        segments.append(HarnPromptSegment(kind: kind, text: text, lineRange: line...(line + newlines)))
        line += newlines
    }

    // MARK: - Construct recognition

    private func scanConstruct(at open: Int) -> [ScannedPiece]? {
        var bodyStart = open + 2
        if bodyStart < chars.count, chars[bodyStart] == "-" { bodyStart += 1 }

        if bodyStart < chars.count, chars[bodyStart] == "#" {
            // An unterminated comment runs to end of file, matching how the
            // engine consumes it before reporting the error.
            let end = find("#}}", from: bodyStart + 1).map { $0 + 3 } ?? chars.count
            return [(.comment, open..<end)]
        }

        guard let end = findDirectiveClose(from: bodyStart) else { return nil }
        let body = directiveBody(open..<end)
        guard body == "raw" else {
            return [(.directive(keyword: firstWord(body)), open..<end)]
        }
        guard let close = findEndRaw(from: end) else {
            return [(.rawOpen, open..<end), (.rawBody, end..<chars.count)]
        }
        return [(.rawOpen, open..<end), (.rawBody, end..<close.lowerBound), (.rawClose, close)]
    }

    /// Locate the `{{ endraw }}` that closes a raw block. Raw blocks do not
    /// nest: the engine takes the first `endraw` it finds.
    private func findEndRaw(from start: Int) -> Range<Int>? {
        var index = start
        while let open = find("{{", from: index) {
            var bodyStart = open + 2
            if bodyStart < chars.count, chars[bodyStart] == "-" { bodyStart += 1 }
            guard let end = findDirectiveClose(from: bodyStart) else { return nil }
            if directiveBody(open..<end) == "endraw" { return open..<end }
            index = end
        }
        return nil
    }

    /// Index just past the `}}` that closes a directive. Quoted strings may
    /// contain `}}`, so the scan tracks them.
    private func findDirectiveClose(from start: Int) -> Int? {
        var index = start
        var quote: Character?
        while index < chars.count {
            let ch = chars[index]
            if let open = quote {
                if ch == "\\" { index += 2; continue }
                if ch == open { quote = nil }
                index += 1
                continue
            }
            if ch == "\"" || ch == "'" {
                quote = ch
                index += 1
                continue
            }
            if ch == "}", index + 1 < chars.count, chars[index + 1] == "}" { return index + 2 }
            index += 1
        }
        return nil
    }

    /// The directive body with both delimiters, whitespace-control markers, and
    /// surrounding whitespace removed.
    private func directiveBody(_ range: Range<Int>) -> String {
        var start = range.lowerBound + 2
        var end = range.upperBound - 2
        if start < end, chars[start] == "-" { start += 1 }
        if start < end, chars[end - 1] == "-" { end -= 1 }
        return String(chars[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func firstWord(_ body: String) -> String {
        String(body.prefix { !$0.isWhitespace })
    }

    private func isDirectiveOpen(at index: Int) -> Bool {
        chars[index] == "{" && index + 1 < chars.count && chars[index + 1] == "{"
    }

    private func find(_ needle: String, from start: Int) -> Int? {
        let pattern = Array(needle)
        guard !pattern.isEmpty else { return nil }
        var index = max(0, start)
        while index + pattern.count <= chars.count {
            var offset = 0
            while offset < pattern.count, chars[index + offset] == pattern[offset] { offset += 1 }
            if offset == pattern.count { return index }
            index += 1
        }
        return nil
    }
}
