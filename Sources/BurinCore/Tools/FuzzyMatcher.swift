//
//  FuzzyMatcher.swift
//  BurinCore
//
//  Fuzzy string matching for symbol lookup, autocomplete, and close-match
//  suggestions. Matches characters in order (not necessarily contiguous),
//  e.g. "cmpHndlr" matches "completionHandler".
//
//  Shared by editor completion, project search, and host symbol suggestions.
//

import Foundation

public struct FuzzyMatchResult {
    public let score: Int
    public let matchedIndices: [Int]

    public init(score: Int, matchedIndices: [Int]) {
        self.score = score
        self.matchedIndices = matchedIndices
    }
}

public enum FuzzyMatcher {

    /// Perform fuzzy matching of `pattern` against `text`.
    /// Returns nil if no match. Higher score = better match.
    ///
    /// Scoring:
    /// - Exact prefix match: +20 bonus
    /// - Consecutive character matches: +5 each
    /// - Match at word boundary (after _, uppercase in camelCase): +8
    /// - Match at start of string: +10
    /// - Penalty for gaps between matches: -1 per gap character
    public static func match(pattern: String, text: String) -> FuzzyMatchResult? {
        guard !pattern.isEmpty else { return FuzzyMatchResult(score: 0, matchedIndices: []) }
        guard !text.isEmpty else { return nil }

        let patternChars = Array(pattern.lowercased())
        let textChars = Array(text)
        let textLower = Array(text.lowercased())

        guard patternChars.count <= textChars.count else { return nil }

        var matchedIndices: [Int] = []
        var patternIdx = 0
        var score = 0
        var lastMatchIdx = -1

        for (textIdx, char) in textLower.enumerated() {
            guard patternIdx < patternChars.count else { break }

            if char == patternChars[patternIdx] {
                matchedIndices.append(textIdx)
                score += scoreForMatch(textIdx: textIdx, lastMatchIdx: lastMatchIdx, textChars: textChars)
                lastMatchIdx = textIdx
                patternIdx += 1
            }
        }

        guard patternIdx == patternChars.count else { return nil }

        if text.lowercased().hasPrefix(pattern.lowercased()) {
            score += 20
        }

        score += max(0, 10 - (textChars.count - patternChars.count))

        return FuzzyMatchResult(score: score, matchedIndices: matchedIndices)
    }

    /// Calculate score contribution for a single character match.
    private static func scoreForMatch(textIdx: Int, lastMatchIdx: Int, textChars: [Character]) -> Int {
        var bonus = 0

        if textIdx == 0 { bonus += 10 }

        if lastMatchIdx >= 0 && textIdx == lastMatchIdx + 1 {
            bonus += 5
        }

        if textIdx > 0 {
            bonus += wordBoundaryBonus(textChars: textChars, textIdx: textIdx)
        }

        if lastMatchIdx >= 0 {
            let gap = textIdx - lastMatchIdx - 1
            bonus -= gap
        }

        return bonus
    }

    /// Bonus for matching at a word boundary (after _, ., / or camelCase transition).
    private static func wordBoundaryBonus(textChars: [Character], textIdx: Int) -> Int {
        let prev = textChars[textIdx - 1]
        let curr = textChars[textIdx]
        if prev == "_" || prev == "." || prev == "/" {
            return 8
        } else if curr.isUppercase && prev.isLowercase {
            return 8
        }
        return 0
    }

    /// Find the best fuzzy matches for `query` in a list of candidates.
    /// Returns up to `limit` results sorted by score descending.
    public static func bestMatches(query: String, candidates: [String], limit: Int = 3) -> [String] {
        var scored: [(name: String, score: Int)] = []
        for candidate in candidates {
            if let result = match(pattern: query, text: candidate) {
                scored.append((candidate, result.score))
            }
        }
        return scored.sorted { $0.score > $1.score }.prefix(limit).map(\.name)
    }
}
