//
//  MultiLanguageHighlighter+HarnPrompt.swift
//  burin
//
//  Syntax highlighting for `.harn.prompt` files: the Markdown grammar colors
//  the body, and this overlay classifies the template constructs on top of it.
//

import Foundation

extension MultiLanguageHighlighter {

    /// A prompt file is a Markdown body with Harn template constructs overlaid.
    /// The Markdown grammar colors the whole file so Markdown keeps one owner;
    /// each template construct then replaces whatever Markdown made of it.
    func harnPromptSpans(for code: String, in range: NSRange) -> [SyntaxSpan] {
        var markdown = session(for: .markdown)?.spans(for: code, in: range) ?? []
        var overlay: [SyntaxSpan] = []
        var offset = 0
        for segment in HarnPromptTemplateScanner.scan(code) {
            let length = (segment.text as NSString).length
            defer { offset += length }
            let segmentRange = NSRange(location: offset, length: length)
            guard segment.kind != .markdown, NSIntersectionRange(segmentRange, range).length > 0 else { continue }
            markdown = markdown.flatMap { Self.subtract(segmentRange, from: $0) }
            var pieceStart = offset
            for (piece, token) in templateTokens(segment) {
                let pieceRange = NSRange(location: pieceStart, length: (piece as NSString).length)
                pieceStart = NSMaxRange(pieceRange)
                let clipped = NSIntersectionRange(pieceRange, range)
                if token != .text, clipped.length > 0 {
                    overlay.append(SyntaxSpan(range: clipped, token: token))
                }
            }
        }
        return (markdown + overlay).sorted { $0.range.location < $1.range.location }
    }

    private static func subtract(_ cut: NSRange, from span: SyntaxSpan) -> [SyntaxSpan] {
        guard NSIntersectionRange(cut, span.range).length > 0 else { return [span] }
        var kept: [SyntaxSpan] = []
        if span.range.location < cut.location {
            kept.append(SyntaxSpan(range: NSRange(span.range.location..<cut.location), token: span.token))
        }
        if NSMaxRange(span.range) > NSMaxRange(cut) {
            kept.append(SyntaxSpan(range: NSRange(NSMaxRange(cut)..<NSMaxRange(span.range)), token: span.token))
        }
        return kept
    }

    private func templateTokens(_ segment: HarnPromptSegment) -> [(String, TokenType)] {
        switch segment.kind {
        case .markdown:
            return []
        case .comment:
            return [(segment.text, .comment)]
        case .rawOpen, .rawClose:
            return [(segment.text, .keyword)]
        case .rawBody:
            // The engine passes a raw body through verbatim, so nothing in it
            // carries meaning worth coloring.
            return [(segment.text, .text)]
        case .directive:
            return tokenizeTemplateDirective(segment.text)
        }
    }

    /// Classify one `{{ ... }}` directive. `text` includes both delimiters and
    /// any `-` whitespace-control markers.
    private func tokenizeTemplateDirective(_ text: String) -> [(String, TokenType)] {
        let chars = Array(text)
        guard chars.count > 4 else { return [(text, .punctuation)] }

        var openEnd = 2
        if chars[openEnd] == "-" { openEnd += 1 }
        var closeStart = chars.count - 2
        if closeStart > openEnd, chars[closeStart - 1] == "-" { closeStart -= 1 }

        var tokens: [(String, TokenType)] = [(String(chars[0..<openEnd]), .punctuation)]
        tokens.append(contentsOf: tokenizeDirectiveBody(Array(chars[openEnd..<closeStart])))
        tokens.append((String(chars[closeStart...]), .punctuation))
        return tokens
    }

    private func tokenizeDirectiveBody(_ chars: [Character]) -> [(String, TokenType)] {
        var tokens: [(String, TokenType)] = []
        var index = 0
        // A single `|` introduces a filter name; `||` is the or-operator.
        var atFilterName = false

        while index < chars.count {
            let ch = chars[index]
            if ch.isWhitespace {
                let start = index
                while index < chars.count, chars[index].isWhitespace { index += 1 }
                tokens.append((String(chars[start..<index]), .text))
                continue
            }
            if ch == "\"" || ch == "'" {
                let start = index
                index = endOfDirectiveString(chars, from: index, quote: ch)
                tokens.append((String(chars[start..<index]), .string))
                atFilterName = false
                continue
            }
            if startsNumber(chars, at: index) {
                let start = index
                index = endOfDirectiveNumber(chars, from: index)
                tokens.append((String(chars[start..<index]), .number))
                atFilterName = false
                continue
            }
            if ch.isLetter || ch == "_" {
                let start = index
                while index < chars.count, chars[index].isLetter || chars[index].isNumber || chars[index] == "_" {
                    index += 1
                }
                let word = String(chars[start..<index])
                tokens.append((word, classifyDirectiveWord(word, isFilterName: atFilterName)))
                atFilterName = false
                continue
            }
            let symbol = directiveSymbol(chars, at: index)
            atFilterName = symbol.0 == "|"
            tokens.append(symbol)
            index += symbol.0.count
        }

        return tokens
    }

    private func classifyDirectiveWord(_ word: String, isFilterName: Bool) -> TokenType {
        if isFilterName {
            // An unrecognised filter stays uncoloured rather than being passed
            // off as one the engine would accept.
            return HarnPromptTemplate.filterNames.contains(word) ? .function : .variable
        }
        return HarnPromptTemplate.isKeyword(word) ? .keyword : .variable
    }

    private func startsNumber(_ chars: [Character], at index: Int) -> Bool {
        if chars[index].isNumber { return true }
        return chars[index] == "-" && index + 1 < chars.count && chars[index + 1].isNumber
    }

    private func endOfDirectiveNumber(_ chars: [Character], from index: Int) -> Int {
        var end = index + 1
        while end < chars.count {
            if chars[end].isNumber {
                end += 1
            } else if chars[end] == ".", end + 1 < chars.count, chars[end + 1].isNumber {
                end += 2
            } else {
                break
            }
        }
        return end
    }

    private func endOfDirectiveString(_ chars: [Character], from index: Int, quote: Character) -> Int {
        var end = index + 1
        while end < chars.count {
            if chars[end] == "\\" { end += 2; continue }
            if chars[end] == quote { return end + 1 }
            end += 1
        }
        return min(end, chars.count)
    }

    /// One operator or punctuation token. The token is built from whole
    /// elements of `chars`, so its character count is what the caller advances.
    private func directiveSymbol(_ chars: [Character], at index: Int) -> (String, TokenType) {
        let twoCharOperators: Set<String> = ["==", "!=", "<=", ">=", "&&", "||"]
        if index + 1 < chars.count {
            let pair = String(chars[index...(index + 1)])
            if twoCharOperators.contains(pair) { return (pair, .operator) }
        }
        let ch = chars[index]
        if ch == "|" || ch == "<" || ch == ">" || ch == "!" {
            return (String(ch), .operator)
        }
        return (String(ch), .punctuation)
    }
}
