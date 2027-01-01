//
//  TreeSitterHighlighter.swift
//  BurinApp
//
//  Query-driven syntax highlighting. A session keeps one incrementally edited
//  parse tree per document, including the trees of injected languages, and
//  answers "which theme role covers each character in this range" from the
//  grammars' own highlight queries.
//

import Foundation
import SwiftTreeSitter
import SwiftTreeSitterLayer

/// A run of source text that one theme role colors. UTF-16 range.
struct SyntaxSpan: Equatable {
    let range: NSRange
    let token: TokenType
}

extension TokenType {
    /// Maps a highlight-query capture name to a theme role. Capture names are
    /// dotted from general to specific (`function.method.call`); the longest
    /// listed prefix decides. Names with no listed prefix (`spell`, `embedded`)
    /// leave the text as it is.
    init?(captureName: String) {
        var name = Substring(captureName)
        while true {
            if let role = Self.captureRoles[name] {
                self = role
                return
            }
            guard let dot = name.lastIndex(of: ".") else { return nil }
            name = name[..<dot]
        }
    }

    private static let captureRoles: [Substring: TokenType] = [
        "keyword": .keyword, "conditional": .keyword, "repeat": .keyword,
        "include": .keyword, "exception": .keyword, "storageclass": .keyword,
        "tag": .keyword, "markup.heading": .keyword, "text.title": .keyword,
        "variable.builtin": .keyword, "attribute": .keyword,
        "type": .type, "constructor": .type, "namespace": .type, "module": .type,
        "function": .function, "method": .function, "markup.link": .function, "text.reference": .function,
        "property.key": .keyword, "markup.strong": .keyword, "text.strong": .keyword,
        "markup.italic": .type, "text.emphasis": .type,
        "string": .string, "character": .string, "escape": .string,
        "markup.raw": .string, "text.literal": .string,
        "markup.link.url": .string, "text.uri": .string,
        "number": .number, "float": .number, "constant.numeric": .number,
        "boolean": .constant, "constant": .constant,
        "comment": .comment,
        "operator": .operator,
        "punctuation": .punctuation,
        "variable": .variable, "property": .variable, "field": .variable, "parameter": .variable,
        "label": .variable,
        "none": .text
    ]
}

final class TreeSitterHighlightSession {
    private var layer: LanguageLayer
    private let makeLayer: () -> LanguageLayer?
    private var source = ""
    private var text: NSString = ""
    private var content = LanguageLayer.Content(string: "")
    private var hasParsed = false
    private let languageName: String
    private let embedded: EmbeddedLanguages

    /// Notes that some other language was found inside this one.
    private final class EmbeddedLanguages { var areUsed = false }

    /// The library never lets go of a stretch of another language, so text taken
    /// out of a Markdown code fence keeps the code's colors until `startOver`.
    private(set) var mayBeStale = false

    init?(language: TreeSitterLanguage) {
        guard let configuration = SyntaxGrammar.configuration(for: language) else { return nil }
        let embedded = EmbeddedLanguages()
        let makeLayer = {
            try? LanguageLayer(languageConfig: configuration, configuration: .init(languageProvider: { name in
                let found = SyntaxGrammar.injectedConfiguration(named: name)
                if found != nil { embedded.areUsed = true }
                return found
            }))
        }
        guard let layer = makeLayer() else { return nil }
        self.layer = layer
        self.embedded = embedded
        self.makeLayer = makeLayer
        self.languageName = language.rawValue
    }

    /// Spans inside `range`, sorted and non-overlapping. Uncolored gaps are
    /// omitted. An edit reparses only the edited region, and only text whose
    /// highlighting the edit could have changed is queried again.
    func spans(for source: String, in range: NSRange) -> [SyntaxSpan] {
        update(source)
        let length = text.length
        let start = max(0, min(range.location, length))
        let end = max(start, min(NSMaxRange(range), length))
        guard end > start else { return [] }
        let window = NSRange(location: start, length: end - start)

        var missing = IndexSet(integersIn: start..<end).subtracting(resolved)
        if !missing.isEmpty {
            if let invalidated = try? layer.resolveSublayers(with: content, in: missing) {
                for range in invalidated.rangeView { forget(range) }
                missing = IndexSet(integersIn: start..<end).subtracting(resolved)
            }
            var fresh: [SyntaxSpan] = []
            for gap in missing.rangeView {
                let gapRange = NSRange(gap)
                fresh += resolve(captures(in: gapRange), in: gapRange)
            }
            resolvedSpans = Self.merge(resolvedSpans, fresh)
            resolved.formUnion(missing)
        }
        return Self.clip(resolvedSpans, to: window)
    }

    // MARK: - Resolved-span cache

    /// Spans already resolved for the current text, and the characters they
    /// account for (colored or not). Edits shift what they did not touch.
    private var resolvedSpans: [SyntaxSpan] = []
    private var resolved = IndexSet()

    private func update(_ newSource: String) {
        if hasParsed, newSource.isSameText(as: source) { return }
        let oldText = text
        let newText = newSource as NSString
        let isFull = !hasParsed
        mayBeStale = !isFull && embedded.areUsed
        source = newSource
        text = newText
        hasParsed = true
        content = LanguageLayer.Content(string: newSource)
        let edit = Self.edit(from: isFull ? "" : oldText, to: newText)
        // Injections resolve per queried window in `spans`; resolving them for
        // the whole edit reparses every injected range of a language at once
        // (all of a Markdown file's inline text, for one keystroke).
        let changed = recordParseTime(language: languageName, byteCount: newText.length * 2, isFull: isFull) {
            layer.didChangeContent(content, using: edit, resolveSublayers: false)
        }
        if isFull {
            resolved = IndexSet()
            resolvedSpans = []
        } else {
            invalidate(edit: edit, oldText: oldText, newText: newText, changed: changed)
        }
    }

    /// Parses the whole text again, which a large file makes too slow to do on
    /// every key.
    func startOver() {
        guard mayBeStale, let fresh = makeLayer() else { return }
        layer = fresh
        embedded.areUsed = false
        hasParsed = false
        update(source)
    }

    /// Drops cached spans the edit could have changed: the edited lines and
    /// every range whose syntax tree changed. The rest moves with the edit.
    private func invalidate(edit: InputEdit, oldText: NSString, newText: NSString, changed: IndexSet) {
        let start = Int(edit.startByte) / 2
        let oldEnd = Int(edit.oldEndByte) / 2
        let newEnd = Int(edit.newEndByte) / 2
        let oldLines = Self.lineBounds(start..<oldEnd, in: oldText)
        forget(oldLines)

        let delta = newEnd - oldEnd
        if delta != 0 {
            resolved.shift(startingAt: oldLines.upperBound, by: delta)
            resolvedSpans = resolvedSpans.map { span in
                span.range.location >= oldLines.upperBound
                    ? SyntaxSpan(range: NSRange(location: span.range.location + delta, length: span.range.length), token: span.token)
                    : span
            }
        }

        forget(Self.lineBounds(start..<newEnd, in: newText))
        for range in changed.rangeView {
            forget(range)
        }
    }

    private func forget(_ range: Range<Int>) {
        guard !range.isEmpty, !resolved.isEmpty else { return }
        resolved.remove(integersIn: range)
        var kept: [SyntaxSpan] = []
        kept.reserveCapacity(resolvedSpans.count)
        for span in resolvedSpans {
            let lower = span.range.location
            let upper = NSMaxRange(span.range)
            guard upper > range.lowerBound, lower < range.upperBound else {
                kept.append(span)
                continue
            }
            if lower < range.lowerBound {
                kept.append(SyntaxSpan(range: NSRange(lower..<range.lowerBound), token: span.token))
            }
            if upper > range.upperBound {
                kept.append(SyntaxSpan(range: NSRange(range.upperBound..<upper), token: span.token))
            }
        }
        resolvedSpans = kept
    }

    /// Whole lines covering `range`, including the line break that ends them.
    private static func lineBounds(_ range: Range<Int>, in text: NSString) -> Range<Int> {
        let length = text.length
        let lower = min(range.lowerBound, length)
        let upper = min(max(range.upperBound, lower), length)
        let lines = text.lineRange(for: NSRange(lower..<upper))
        return lines.location..<max(NSMaxRange(lines), min(upper + 1, length))
    }

    private static func merge(_ lhs: [SyntaxSpan], _ rhs: [SyntaxSpan]) -> [SyntaxSpan] {
        guard !lhs.isEmpty else { return rhs }
        guard !rhs.isEmpty else { return lhs }
        var merged: [SyntaxSpan] = []
        merged.reserveCapacity(lhs.count + rhs.count)
        var left = 0
        var right = 0
        while left < lhs.count || right < rhs.count {
            if right == rhs.count || (left < lhs.count && lhs[left].range.location < rhs[right].range.location) {
                merged.append(lhs[left])
                left += 1
            } else {
                merged.append(rhs[right])
                right += 1
            }
        }
        return merged
    }

    private static func clip(_ spans: [SyntaxSpan], to window: NSRange) -> [SyntaxSpan] {
        var lower = 0
        var upper = spans.count
        while lower < upper {
            let mid = (lower + upper) / 2
            if NSMaxRange(spans[mid].range) <= window.location { lower = mid + 1 } else { upper = mid }
        }
        var result: [SyntaxSpan] = []
        var index = lower
        while index < spans.count, spans[index].range.location < NSMaxRange(window) {
            let clipped = NSIntersectionRange(spans[index].range, window)
            if clipped.length > 0 {
                result.append(SyntaxSpan(range: clipped, token: spans[index].token))
            }
            index += 1
        }
        return result
    }

    private struct Capture {
        let range: NSRange
        let token: TokenType
        let depth: Int
        let pattern: Int
    }

    private func captures(in window: NSRange) -> [Capture] {
        let text = self.text
        let context = SwiftTreeSitter.Predicate.Context(textProvider: { range, _ in
            NSMaxRange(range) <= text.length ? text.substring(with: range) : nil
        })
        guard let cursor = try? layer.executeQuery(.highlights, in: IndexSet(integersIn: Range(window)!)) else {
            return []
        }
        var captures: [Capture] = []
        for match in cursor where match.allowed(in: context) && Self.luaMatchAllows(match, context: context) {
            for capture in match.captures {
                guard let name = capture.name, !name.hasPrefix("_"),
                      let token = TokenType(captureName: name) else { continue }
                let range = NSIntersectionRange(capture.range, window)
                guard range.length > 0 else { continue }
                captures.append(Capture(range: range, token: token, depth: capture.depth, pattern: capture.patternIndex))
            }
        }
        return captures
    }

    /// Neovim queries spell regex tests `#lua-match?`; SwiftTreeSitter treats
    /// unknown predicates as always true, which would apply the capture to
    /// every node. The patterns the bundled queries use are valid regexes.
    private static func luaMatchAllows(_ match: QueryMatch, context: SwiftTreeSitter.Predicate.Context) -> Bool {
        for predicate in match.predicates {
            guard case let .generic(name, strings, captureNames) = predicate, name == "lua-match?",
                  let pattern = strings.first,
                  let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for capture in match.captures where captureNames.contains(capture.name ?? "") {
                guard let value = context.textProvider(capture.range, capture.node.pointRange),
                      regex.firstMatch(in: value, range: NSRange(location: 0, length: (value as NSString).length)) != nil
                else { return false }
            }
        }
        return true
    }

    /// Paints captures outermost first, so a nested capture overrides its
    /// container, an injected language overrides its host, and for the same
    /// node the later pattern wins.
    private func resolve(_ captures: [Capture], in window: NSRange) -> [SyntaxSpan] {
        guard !captures.isEmpty else { return [] }
        let ordered = captures.sorted {
            if $0.range.location != $1.range.location { return $0.range.location < $1.range.location }
            if $0.range.length != $1.range.length { return $0.range.length > $1.range.length }
            if $0.depth != $1.depth { return $0.depth < $1.depth }
            return $0.pattern < $1.pattern
        }
        let unpainted = UInt8.max
        var paint = [UInt8](repeating: unpainted, count: window.length)
        for capture in ordered {
            let lower = capture.range.location - window.location
            let value = capture.token.rawValue
            for index in lower..<(lower + capture.range.length) {
                paint[index] = value
            }
        }

        var spans: [SyntaxSpan] = []
        var runStart = 0
        while runStart < paint.count {
            let value = paint[runStart]
            var runEnd = runStart + 1
            while runEnd < paint.count, paint[runEnd] == value { runEnd += 1 }
            if value != unpainted, let token = TokenType(rawValue: value), token != .text {
                spans.append(SyntaxSpan(range: NSRange(location: window.location + runStart, length: runEnd - runStart), token: token))
            }
            runStart = runEnd
        }
        return spans
    }

    // MARK: - Edit computation

    /// The single replaced region between two snapshots: common prefix and
    /// suffix are kept. Byte offsets are UTF-16 code units times two.
    private static func edit(from oldText: NSString, to newText: NSString) -> InputEdit {
        let oldLength = oldText.length
        let newLength = newText.length
        let prefix = commonLength(oldText, newText, limit: min(oldLength, newLength), fromEnd: false)
        let suffix = commonLength(oldText, newText, limit: min(oldLength, newLength) - prefix, fromEnd: true)
        let oldEnd = oldLength - suffix
        let newEnd = newLength - suffix
        return InputEdit(
            startByte: UInt32(prefix * 2),
            oldEndByte: UInt32(oldEnd * 2),
            newEndByte: UInt32(newEnd * 2),
            startPoint: point(atUTF16Offset: prefix, in: oldText),
            oldEndPoint: point(atUTF16Offset: oldEnd, in: oldText),
            newEndPoint: point(atUTF16Offset: newEnd, in: newText)
        )
    }

    /// Length of the shared prefix (or suffix) of two strings, compared a
    /// block of UTF-16 units at a time.
    private static func commonLength(_ lhs: NSString, _ rhs: NSString, limit: Int, fromEnd: Bool) -> Int {
        let block = 4096
        var lhsBuffer = [unichar](repeating: 0, count: block)
        var rhsBuffer = [unichar](repeating: 0, count: block)
        var matched = 0
        while matched < limit {
            let count = min(block, limit - matched)
            let lhsStart = fromEnd ? lhs.length - matched - count : matched
            let rhsStart = fromEnd ? rhs.length - matched - count : matched
            lhs.getCharacters(&lhsBuffer, range: NSRange(location: lhsStart, length: count))
            rhs.getCharacters(&rhsBuffer, range: NSRange(location: rhsStart, length: count))
            if memcmp(lhsBuffer, rhsBuffer, count * MemoryLayout<unichar>.size) == 0 {
                matched += count
                continue
            }
            if fromEnd {
                var index = count - 1
                while lhsBuffer[index] == rhsBuffer[index] { index -= 1; matched += 1 }
            } else {
                var index = 0
                while lhsBuffer[index] == rhsBuffer[index] { index += 1; matched += 1 }
            }
            return matched
        }
        return matched
    }

    private static func point(atUTF16Offset offset: Int, in text: NSString) -> Point {
        let end = min(offset, text.length)
        guard end > 0 else { return .zero }
        var row = 0
        var lineStart = 0
        var searchRange = NSRange(location: 0, length: end)
        while true {
            let found = text.range(of: "\n", options: .literal, range: searchRange)
            guard found.location != NSNotFound else { break }
            row += 1
            lineStart = found.location + 1
            searchRange = NSRange(location: lineStart, length: end - lineStart)
        }
        return Point(row: row, column: (end - lineStart) * 2)
    }
}
