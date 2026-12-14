//
//  NextEditPredictionService.swift
//  burin
//
//  Same-buffer next-edit prediction for inline completions. The first
//  steel thread is deterministic propagation: when a user replaces one
//  whole identifier with another, offer the remaining whole-token sites
//  as a Tab-walkable edit chain.
//

import Foundation

struct NextEditPredictionSeed: Equatable {
    let chainID: String
    let filePath: String
    let projectRoot: String?
    let language: String
    let originalText: String
    let replacementText: String
    let editedRangeBefore: NSRange
    let cursorAfterEdit: Int
}

struct NextEditPredictionCandidate: Identifiable, Equatable {
    let id: String
    let chainID: String
    let index: Int
    let filePath: String
    let range: NSRange
    let originalText: String
    let replacementText: String
    let line: Int
    let character: Int
}

struct NextEditPredictionChain: Equatable {
    let id: String
    let seed: NextEditPredictionSeed
    let candidates: [NextEditPredictionCandidate]
}

enum NextEditPredictionService {
    private static let maxCandidates = 24
    private static let identifierPattern = #"^[A-Za-z_][A-Za-z0-9_]*$"#
    private static let identifierCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_"))

    @MainActor
    static func seed(
        beforeContent: String,
        affectedRange: NSRange,
        replacementString: String?,
        filePath: String?,
        projectRoot: String?,
        defaults: UserDefaults = .standard
    ) -> NextEditPredictionSeed? {
        guard let filePath, !filePath.isEmpty else { return nil }
        guard let replacementString, !replacementString.isEmpty else { return nil }
        guard affectedRange.location != NSNotFound, affectedRange.length > 0 else { return nil }
        let before = beforeContent as NSString
        guard NSMaxRange(affectedRange) <= before.length else { return nil }
        guard !replacementString.contains(where: \.isNewline) else { return nil }

        let original = before.substring(with: affectedRange)
        guard original != replacementString else { return nil }
        guard isIdentifier(original), isIdentifier(replacementString) else { return nil }
        guard isWholeIdentifierRange(affectedRange, in: before) else { return nil }

        let language = completionLanguage(for: filePath)
        guard InlineCompletionPolicy.isLanguageEnabled(language, defaults: defaults) else { return nil }

        return NextEditPredictionSeed(
            chainID: UUID().uuidString,
            filePath: filePath,
            projectRoot: projectRoot,
            language: language,
            originalText: original,
            replacementText: replacementString,
            editedRangeBefore: affectedRange,
            cursorAfterEdit: affectedRange.location + (replacementString as NSString).length
        )
    }

    static func chain(from seed: NextEditPredictionSeed, afterContent content: String) -> NextEditPredictionChain? {
        let text = content as NSString
        let ranges = wholeIdentifierRanges(of: seed.originalText, in: text)
        guard !ranges.isEmpty else { return nil }

        let ordered = ranges
            .sorted { lhs, rhs in
                if lhs.location >= seed.cursorAfterEdit, rhs.location < seed.cursorAfterEdit {
                    return true
                }
                if lhs.location < seed.cursorAfterEdit, rhs.location >= seed.cursorAfterEdit {
                    return false
                }
                return lhs.location < rhs.location
            }
            .prefix(maxCandidates)

        let candidates = ordered.enumerated().map { offset, range in
            let location = lineAndCharacter(for: range.location, in: text)
            return NextEditPredictionCandidate(
                id: "\(seed.chainID):\(offset):\(range.location):\(range.length)",
                chainID: seed.chainID,
                index: offset,
                filePath: seed.filePath,
                range: range,
                originalText: seed.originalText,
                replacementText: seed.replacementText,
                line: location.line,
                character: location.character
            )
        }

        guard !candidates.isEmpty else { return nil }
        return NextEditPredictionChain(id: seed.chainID, seed: seed, candidates: candidates)
    }

    private static func wholeIdentifierRanges(of needle: String, in text: NSString) -> [NSRange] {
        guard !needle.isEmpty, text.length > 0 else { return [] }
        var ranges: [NSRange] = []
        var searchRange = NSRange(location: 0, length: text.length)
        while searchRange.length > 0 {
            let match = text.range(of: needle, options: [], range: searchRange)
            guard match.location != NSNotFound else { break }
            if isWholeIdentifierRange(match, in: text) {
                ranges.append(match)
            }
            let nextLocation = max(NSMaxRange(match), match.location + 1)
            guard nextLocation <= text.length else { break }
            searchRange = NSRange(location: nextLocation, length: text.length - nextLocation)
        }
        return ranges
    }

    private static func isWholeIdentifierRange(_ range: NSRange, in text: NSString) -> Bool {
        guard range.location >= 0, NSMaxRange(range) <= text.length else { return false }
        if range.location > 0, isIdentifierUnit(text.character(at: range.location - 1)) {
            return false
        }
        if NSMaxRange(range) < text.length, isIdentifierUnit(text.character(at: NSMaxRange(range))) {
            return false
        }
        return true
    }

    private static func isIdentifier(_ value: String) -> Bool {
        value.range(of: identifierPattern, options: .regularExpression) != nil
    }

    private static func isIdentifierUnit(_ unit: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(unit) else { return false }
        return identifierCharacters.contains(scalar)
    }

    private static func lineAndCharacter(for offset: Int, in text: NSString) -> (line: Int, character: Int) {
        var line = 1
        var lineStart = 0
        let safeOffset = min(max(0, offset), text.length)
        guard safeOffset > 0 else { return (1, 0) }

        for index in 0..<safeOffset where text.character(at: index) == 0x0A {
            line += 1
            lineStart = index + 1
        }
        return (line, safeOffset - lineStart)
    }

    private static func completionLanguage(for filePath: String) -> String {
        let fileExt = (filePath as NSString).pathExtension
        return LanguageRegistry.shared.language(forExtension: fileExt)?.id ?? fileExt
    }
}
