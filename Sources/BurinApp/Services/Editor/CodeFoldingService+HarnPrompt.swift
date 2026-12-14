//
//  CodeFoldingService+HarnPrompt.swift
//  burin
//
//  Fold regions contributed by Harn prompt templates: `{{ if }}`/`{{ for }}`/
//  `{{ section }}`/`{{ raw }}` blocks and multi-line `{{# #}}` comments.
//

import Foundation

extension FoldRangeDetector {

    /// `if` and `for` are both closed by `{{ end }}`, so openers are paired with
    /// closers by nesting position rather than by keyword. A template whose
    /// blocks do not balance contributes no fold rather than a wrong one.
    static func detectTemplateDirectiveRanges(in text: String) -> [FoldRange] {
        var ranges: [FoldRange] = []
        var openBlocks: [(startLine: Int, closer: String)] = []
        var rawStartLine: Int?

        for segment in HarnPromptTemplateScanner.scan(text) {
            switch segment.kind {
            case .comment:
                ranges.append(
                    contentsOf: foldRange(from: segment.lineRange.lowerBound,
                                          to: segment.lineRange.upperBound,
                                          kind: .comment))
            case .rawOpen:
                rawStartLine = segment.lineRange.lowerBound
            case .rawClose:
                if let start = rawStartLine {
                    ranges.append(
                        contentsOf: foldRange(from: start,
                                              to: segment.lineRange.upperBound,
                                              kind: .templateBlock))
                }
                rawStartLine = nil
            case .directive(let keyword):
                if let closer = HarnPromptTemplate.blockOpeners[keyword] {
                    openBlocks.append((segment.lineRange.lowerBound, closer))
                } else if HarnPromptTemplate.blockClosers.contains(keyword) {
                    guard let opened = openBlocks.last, opened.closer == keyword else { continue }
                    openBlocks.removeLast()
                    ranges.append(
                        contentsOf: foldRange(from: opened.startLine,
                                              to: segment.lineRange.upperBound,
                                              kind: .templateBlock))
                }
            case .markdown, .rawBody:
                continue
            }
        }

        return ranges
    }

    private static func foldRange(from startLine: Int, to endLine: Int, kind: FoldKind) -> [FoldRange] {
        guard endLine > startLine else { return [] }
        return [FoldRange(startLine: startLine, endLine: endLine, kind: kind)]
    }
}
