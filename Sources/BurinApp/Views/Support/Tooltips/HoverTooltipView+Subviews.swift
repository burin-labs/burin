//
//  HoverTooltipView+Subviews.swift
//  burin
//

import SwiftUI
import AppKit
import BurinCore

// MARK: - Markdown Parser for LSP Hover

enum HoverMarkdownParser {

    /// Parse LSP hover markdown content into structured sections.
    /// Pass a language ID (e.g. "typescript", "python") for language-specific
    /// doc directive parsing. Falls back to generic patterns if nil.
    static func parse(_ markdown: String, language: String? = nil) -> HoverTooltipContent {
        let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return HoverTooltipContent(symbolName: "", sections: [], sourceLanguage: language)
        }

        let docPatterns = language.map { DocFormatRegistry.shared.patterns(forLanguage: $0) } ?? DocFormatRegistry.defaultPatterns
        var ctx = ParseContext(docPatterns: docPatterns)
        let lines = trimmed.components(separatedBy: "\n")
        var i = 0

        while i < lines.count {
            i = processMarkdownLine(lines[i], at: i, lines: lines, ctx: &ctx)
        }

        ctx.flushDocLines()

        if ctx.symbolName.isEmpty && !trimmed.isEmpty {
            ctx.symbolName = extractSymbolName(from: lines.first ?? "")
        }

        return HoverTooltipContent(symbolName: ctx.symbolName, sections: ctx.sections, sourceLanguage: language, isDeprecated: ctx.isDeprecated)
    }

    private static func processMarkdownLine(_ line: String, at i: Int, lines: [String], ctx: inout ParseContext) -> Int {
        if line.hasPrefix("```") {
            return parseFencedCodeBlock(at: i, lines: lines, ctx: &ctx)
        }

        let trimmedLine = line.trimmingCharacters(in: .whitespaces)
        if trimmedLine == "---" || trimmedLine == "***" {
            ctx.flushDocLines()
            ctx.sections.append(.separator)
            return i + 1
        }

        ctx.pendingDocLines.append(trimmedLine.isEmpty ? "" : line)
        return i + 1
    }

    private static func parseFencedCodeBlock(at i: Int, lines: [String], ctx: inout ParseContext) -> Int {
        ctx.flushDocLines()
        let lang = String(lines[i].dropFirst(3)).trimmingCharacters(in: .whitespaces)
        var codeLines: [String] = []
        var idx = i + 1
        while idx < lines.count && !lines[idx].hasPrefix("```") {
            codeLines.append(lines[idx])
            idx += 1
        }
        let code = codeLines.joined(separator: "\n")

        if ctx.sections.isEmpty && ctx.symbolName.isEmpty {
            ctx.symbolName = extractSymbolName(from: code)
            ctx.sections.append(.codeSignature(code))
        } else {
            ctx.sections.append(.codeBlock(language: lang.isEmpty ? "text" : lang, code: code))
        }
        return idx + 1
    }

    private struct ParseContext {
        let docPatterns: DocDirectivePatterns
        var sections: [HoverTooltipContent.HoverSection] = []
        var symbolName = ""
        var isDeprecated = false
        var pendingDocLines: [String] = []

        mutating func flushDocLines() {
            guard !pendingDocLines.isEmpty else { return }
            let text = pendingDocLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            pendingDocLines = []
            guard !text.isEmpty else { return }
            let parsed = HoverMarkdownParser.parseDocDirectives(text, patterns: docPatterns)
            sections.append(contentsOf: parsed.sections)
            if parsed.isDeprecated { isDeprecated = true }
        }
    }

    // MARK: - TSDoc/JSDoc Directive Parsing

    /// Result of parsing TSDoc directives from a documentation block.
    struct TSDocResult {
        var sections: [HoverTooltipContent.HoverSection]
        var isDeprecated: Bool
    }

    /// Parse documentation directives from text using language-specific patterns.
    /// Handles: @param, @returns/@return, @example, @deprecated, @see, @throws,
    /// plus Swift DocC, Python reST, Rust section headers, etc.
    static func parseDocDirectives(_ text: String, patterns: DocDirectivePatterns) -> TSDocResult {
        var ctx = DocParseContext(patterns: patterns)
        let lines = text.components(separatedBy: "\n")
        var i = 0

        while i < lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            i = processDocLine(line, at: i, lines: lines, ctx: &ctx)
        }

        ctx.flushPlainDoc()
        ctx.flushParams()
        return TSDocResult(sections: ctx.sections, isDeprecated: ctx.isDeprecated)
    }

    private static func processDocLine(_ line: String, at i: Int, lines: [String], ctx: inout DocParseContext) -> Int {
        var idx = i

        if let parsed = matchParamPatterns(line, patterns: ctx.patterns.paramPatterns) {
            ctx.flushPlainDoc()
            ctx.params.append(parsed)
            idx += 1
            idx = collectParamContinuation(at: idx, lines: lines, ctx: &ctx)
            return idx
        }

        if let returnMatch = matchReturnPatterns(line, patterns: ctx.patterns.returnPatterns) {
            ctx.flushPlainDoc(); ctx.flushParams()
            ctx.sections.append(.returnType(type: returnMatch.type, description: returnMatch.description))
            return idx + 1
        }

        if let result = tryParseExample(line, at: idx, lines: lines, ctx: &ctx) { return result }
        if let result = tryParseDeprecated(line, at: idx, ctx: &ctx) { return result }
        if let result = tryParseSee(line, at: idx, lines: lines, ctx: &ctx) { return result }

        if let throwsMatch = matchAnyPattern(line, patterns: ctx.patterns.throwsPatterns) {
            ctx.flushPlainDoc(); ctx.flushParams()
            ctx.sections.append(.throwsDoc(throwsMatch))
            return idx + 1
        }

        if let result = tryParseSectionHeader(line, at: idx, lines: lines, ctx: &ctx) { return result }

        ctx.plainDocLines.append(lines[idx])
        return idx + 1
    }

    private static func collectParamContinuation(at startIdx: Int, lines: [String], ctx: inout DocParseContext) -> Int {
        var idx = startIdx
        while idx < lines.count {
            let cont = lines[idx]
            let contTrimmed = cont.trimmingCharacters(in: .whitespaces)
            if contTrimmed.isEmpty || isDirectiveLine(contTrimmed, patterns: ctx.patterns) { break }
            if cont.hasPrefix("  ") || cont.hasPrefix("\t") {
                let last = ctx.params[ctx.params.count - 1]
                ctx.params[ctx.params.count - 1] = HoverTooltipContent.ParameterDoc(
                    name: last.name, type: last.type, description: last.description + " " + contTrimmed)
                idx += 1
            } else { break }
        }
        return idx
    }

    private static func tryParseExample(_ line: String, at i: Int, lines: [String], ctx: inout DocParseContext) -> Int? {
        guard let examplePat = ctx.patterns.examplePattern, matchesPattern(line, pattern: examplePat) else { return nil }
        ctx.flushPlainDoc(); ctx.flushParams()
        var idx = i + 1
        var exampleLines: [String] = []
        while idx < lines.count {
            let elt = lines[idx].trimmingCharacters(in: .whitespaces)
            if isDirectiveLine(elt, patterns: ctx.patterns) { break }
            if elt.hasPrefix("```") { idx += 1; continue }
            exampleLines.append(lines[idx])
            idx += 1
        }
        let code = exampleLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !code.isEmpty { ctx.sections.append(.example(code: code)) }
        return idx
    }

    private static func tryParseDeprecated(_ line: String, at i: Int, ctx: inout DocParseContext) -> Int? {
        guard let depPat = ctx.patterns.deprecatedPattern, matchesPattern(line, pattern: depPat) else { return nil }
        ctx.flushPlainDoc(); ctx.flushParams()
        ctx.isDeprecated = true
        let msg = extractAfterPattern(line, pattern: depPat)
        ctx.sections.append(.deprecation(msg.isEmpty ? "This symbol is deprecated." : msg))
        return i + 1
    }

    private static func tryParseSee(_ line: String, at i: Int, lines: [String], ctx: inout DocParseContext) -> Int? {
        guard let seePat = ctx.patterns.seePattern, let seeMatch = extractMatchingPattern(line, pattern: seePat) else { return nil }
        ctx.flushPlainDoc(); ctx.flushParams()
        var refs = [seeMatch]
        var idx = i + 1
        while idx < lines.count {
            let sl = lines[idx].trimmingCharacters(in: .whitespaces)
            if let nextRef = extractMatchingPattern(sl, pattern: seePat) { refs.append(nextRef); idx += 1 } else { break }
        }
        ctx.sections.append(.seeAlso(refs))
        return idx
    }

    private static func tryParseSectionHeader(_ line: String, at i: Int, lines: [String], ctx: inout DocParseContext) -> Int? {
        guard let headers = ctx.patterns.sectionHeaders else { return nil }
        for (role, headerPattern) in headers where matchesPattern(line, pattern: headerPattern) {
            ctx.flushPlainDoc(); ctx.flushParams()
            var idx = i + 1
            var sectionLines: [String] = []
            while idx < lines.count {
                let sl = lines[idx].trimmingCharacters(in: .whitespaces)
                if sl.hasPrefix("# ") { break }
                sectionLines.append(lines[idx]); idx += 1
            }
            let content = sectionLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !content.isEmpty {
                switch role {
                case "examples": ctx.sections.append(.example(code: content))
                case "panics", "errors", "safety": ctx.sections.append(.throwsDoc("**\(role.capitalized)**: \(content)"))
                default: ctx.sections.append(.documentation(content))
                }
            }
            return idx
        }
        return nil
    }

    /// Mutable context for doc directive parsing to reduce parameter passing.
    struct DocParseContext {
        let patterns: DocDirectivePatterns
        var sections: [HoverTooltipContent.HoverSection] = []
        var isDeprecated = false
        var params: [HoverTooltipContent.ParameterDoc] = []
        var plainDocLines: [String] = []

        mutating func flushPlainDoc() {
            let doc = plainDocLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            plainDocLines = []
            if !doc.isEmpty {
                let resolved = HoverMarkdownParser.resolveInlineLinks(doc, linkPattern: patterns.linkPattern)
                sections.append(.documentation(resolved))
            }
        }

        mutating func flushParams() {
            if !params.isEmpty { sections.append(.parameterList(params)); params = [] }
        }
    }

    // Pattern matching and text processing helpers are in HoverTooltipView+Parsing.swift

}
