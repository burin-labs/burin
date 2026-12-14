//
//  HoverTooltipView+Parsing.swift
//  burin
//

import SwiftUI
import AppKit
import BurinCore

// MARK: - HoverMarkdownParser Pattern Matching & Text Processing

extension HoverMarkdownParser {

    // MARK: - Pattern matching helpers

    static func matchParamPatterns(_ line: String, patterns: [String]) -> HoverTooltipContent.ParameterDoc? {
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
                  let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else {
                continue
            }
            let groupCount = match.numberOfRanges - 1
            if groupCount >= 3 {
                let type = extractGroup(match, at: 1, in: line)
                let name = extractGroup(match, at: 2, in: line)
                var desc = extractGroup(match, at: 3, in: line)
                desc = stripLeadingSeparator(desc)
                return HoverTooltipContent.ParameterDoc(name: name, type: type.isEmpty ? nil : type, description: desc)
            } else if groupCount >= 2 {
                let name = extractGroup(match, at: 1, in: line)
                var desc = extractGroup(match, at: 2, in: line)
                desc = stripLeadingSeparator(desc)
                return HoverTooltipContent.ParameterDoc(name: name, type: nil, description: desc)
            } else if groupCount >= 1 {
                let name = extractGroup(match, at: 1, in: line)
                return HoverTooltipContent.ParameterDoc(name: name, type: nil, description: "")
            }
        }
        return nil
    }

    static func matchReturnPatterns(_ line: String, patterns: [String]) -> (type: String?, description: String)? {
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
                  let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else {
                continue
            }
            let groupCount = match.numberOfRanges - 1
            if groupCount >= 2 {
                let type = extractGroup(match, at: 1, in: line)
                let desc = extractGroup(match, at: 2, in: line).trimmingCharacters(in: .whitespaces)
                return (type: type.isEmpty ? nil : type, description: desc)
            } else if groupCount >= 1 {
                let text = extractGroup(match, at: 1, in: line)
                return parseReturnMatch(text)
            }
        }
        return nil
    }

    static func matchAnyPattern(_ line: String, patterns: [String]) -> String? {
        for pattern in patterns {
            if let result = extractMatchingPattern(line, pattern: pattern) {
                return result
            }
        }
        return nil
    }

    static func matchesPattern(_ line: String, pattern: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return false }
        return regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
    }

    static func extractMatchingPattern(_ line: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: line) else {
            return nil
        }
        return String(line[range]).trimmingCharacters(in: .whitespaces)
    }

    static func extractAfterPattern(_ line: String, pattern: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else {
            return ""
        }
        if match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: line) {
            return String(line[range]).trimmingCharacters(in: .whitespaces)
        }
        let endIndex = line.index(line.startIndex, offsetBy: match.range.location + match.range.length)
        return String(line[endIndex...]).trimmingCharacters(in: .whitespaces)
    }

    static func extractGroup(_ match: NSTextCheckingResult, at index: Int, in line: String) -> String {
        guard index < match.numberOfRanges,
              let range = Range(match.range(at: index), in: line) else { return "" }
        return String(line[range])
    }

    static func stripLeadingSeparator(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespaces)
        if result.hasPrefix("-") || result.hasPrefix("—") {
            result = String(result.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        return result
    }

    static func isDirectiveLine(_ line: String, patterns: DocDirectivePatterns) -> Bool {
        if line.hasPrefix("@") { return true }
        if line.hasPrefix("- Parameter") || line.hasPrefix("- Returns") || line.hasPrefix("- Throws") { return true }
        if line.hasPrefix(":param") || line.hasPrefix(":returns") || line.hasPrefix(":raises") { return true }
        if line.hasPrefix("\\param") || line.hasPrefix("\\return") { return true }
        if line.hasPrefix("# ") { return true }
        return false
    }

    static func parseReturnMatch(_ text: String) -> (type: String?, description: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("{"),
           let closeBrace = trimmed.firstIndex(of: "}") {
            let type = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeBrace])
            let desc = String(trimmed[trimmed.index(after: closeBrace)...])
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "-—"))
                .trimmingCharacters(in: .whitespaces)
            return (type.isEmpty ? nil : type, desc)
        }
        return (nil, trimmed)
    }

    // MARK: - Link & Symbol

    static func resolveInlineLinks(_ text: String, linkPattern: String? = nil) -> String {
        guard let pattern = linkPattern,
              let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return text
        }

        let nsText = text as NSString
        var result = text
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        for match in matches.reversed() {
            guard let fullRange = Range(match.range, in: result),
                  let targetRange = Range(match.range(at: 1), in: result) else { continue }
            let target = String(result[targetRange]).trimmingCharacters(in: .whitespaces)
            var display = target
            if match.numberOfRanges > 2, match.range(at: 2).location != NSNotFound,
               let displayRange = Range(match.range(at: 2), in: result) {
                display = String(result[displayRange]).trimmingCharacters(in: .whitespaces)
            }
            result.replaceSubrange(fullRange, with: display)
        }
        return result
    }

    static func extractSymbolName(from code: String) -> String {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)

        let patterns = [
            "(?:func|class|struct|enum|protocol|typealias|let|var|const|function|interface|type|def)\\s+(\\w+)",
            "^(\\w+)\\s*[:(]",
            "^(\\w+)$"
        ]

        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
               match.numberOfRanges > 1 {
                let range = match.range(at: 1)
                if let swiftRange = Range(range, in: trimmed) {
                    return String(trimmed[swiftRange])
                }
            }
        }

        return String(trimmed.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" }))
    }

    // MARK: - Attributed String

    static func attributedString(from markdown: String, fontSize: CGFloat = 11, isCode: Bool = false) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let font = isCode
            ? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
            : NSFont.systemFont(ofSize: fontSize)
        let textColor = HoverTooltipPalette.primaryText

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = 2

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: paragraphStyle
        ]

        let processed = processInlineMarkdown(markdown, baseAttrs: attrs, fontSize: fontSize, paragraphStyle: paragraphStyle)
        result.append(processed)
        return result
    }

    static func processInlineMarkdown(
        _ text: String,
        baseAttrs: [NSAttributedString.Key: Any],
        fontSize: CGFloat,
        paragraphStyle: NSMutableParagraphStyle
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()

        let parts = text.components(separatedBy: "`")
        if parts.count > 2 {
            for (index, part) in parts.enumerated() {
                if index % 2 == 1 {
                    let codeAttrs: [NSAttributedString.Key: Any] = [
                        .font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .medium),
                        .foregroundColor: HoverTooltipPalette.accent,
                        .paragraphStyle: paragraphStyle
                    ]
                    result.append(NSAttributedString(string: part, attributes: codeAttrs))
                } else {
                    result.append(processBoldItalic(part, baseAttrs: baseAttrs, fontSize: fontSize, paragraphStyle: paragraphStyle))
                }
            }
        } else {
            result.append(processBoldItalic(text, baseAttrs: baseAttrs, fontSize: fontSize, paragraphStyle: paragraphStyle))
        }

        return result
    }

    static func processBoldItalic(
        _ text: String,
        baseAttrs: [NSAttributedString.Key: Any],
        fontSize: CGFloat,
        paragraphStyle: NSMutableParagraphStyle
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        guard let boldRegex = try? NSRegularExpression(pattern: #"\*\*(.+?)\*\*"#),
              let italicRegex = try? NSRegularExpression(pattern: #"\*(.+?)\*"#) else {
            return NSAttributedString(string: text, attributes: baseAttrs)
        }

        let nsText = text as NSString
        var lastEnd = 0

        let boldMatches = boldRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        for match in boldMatches {
            if match.range.location > lastEnd {
                let before = nsText.substring(with: NSRange(location: lastEnd, length: match.range.location - lastEnd))
                result.append(NSAttributedString(string: before, attributes: baseAttrs))
            }
            let boldText = nsText.substring(with: match.range(at: 1))
            var boldAttrs = baseAttrs
            boldAttrs[.font] = NSFont.systemFont(ofSize: fontSize, weight: .bold)
            result.append(NSAttributedString(string: boldText, attributes: boldAttrs))
            lastEnd = match.range.location + match.range.length
        }

        if lastEnd < nsText.length {
            let remaining = nsText.substring(from: lastEnd)
            result.append(processItalicInText(remaining, baseAttrs: baseAttrs, fontSize: fontSize, italicRegex: italicRegex))
        }

        return result
    }

    private static func processItalicInText(
        _ text: String,
        baseAttrs: [NSAttributedString.Key: Any],
        fontSize: CGFloat,
        italicRegex: NSRegularExpression
    ) -> NSAttributedString {
        let italicResult = NSMutableAttributedString()
        let nsRemaining = text as NSString
        var italicLastEnd = 0
        let italicMatches = italicRegex.matches(in: text, range: NSRange(location: 0, length: nsRemaining.length))
        for match in italicMatches {
            if match.range.location > italicLastEnd {
                let before = nsRemaining.substring(with: NSRange(location: italicLastEnd, length: match.range.location - italicLastEnd))
                italicResult.append(NSAttributedString(string: before, attributes: baseAttrs))
            }
            let italicText = nsRemaining.substring(with: match.range(at: 1))
            var italicAttrs = baseAttrs
            italicAttrs[.font] = NSFont.systemFont(ofSize: fontSize, weight: .regular).withTraits(.italicFontMask)
            italicResult.append(NSAttributedString(string: italicText, attributes: italicAttrs))
            italicLastEnd = match.range.location + match.range.length
        }
        if italicLastEnd < nsRemaining.length {
            italicResult.append(NSAttributedString(string: nsRemaining.substring(from: italicLastEnd), attributes: baseAttrs))
        }
        return italicResult
    }
}

// MARK: - NSFont italic helper

extension NSFont {
    func withTraits(_ traits: NSFontTraitMask) -> NSFont {
        let descriptor = fontDescriptor.withSymbolicTraits(NSFontDescriptor.SymbolicTraits(rawValue: UInt32(traits.rawValue)))
        return NSFont(descriptor: descriptor, size: pointSize) ?? self
    }
}
