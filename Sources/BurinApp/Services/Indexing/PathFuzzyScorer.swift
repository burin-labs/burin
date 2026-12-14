//
//  PathFuzzyScorer.swift
//  burin
//
//  Smith-Waterman-inspired DP fuzzy scorer with path/camelCase boundary awareness.
//  Handles smushed path segments ("srccompfoo" → "src/components/Foo.tsx"),
//  acronyms ("CSR" → "CommandSafetyRunner.swift"), and general subsequence matching.
//

import Foundation

enum PathFuzzyScorer {

    struct ScoredMatch {
        let score: Int
        let matchedIndices: [Int]
    }

    // MARK: - Main scoring entry point

    static func score(query: String, target: String) -> ScoredMatch? {
        let queryLower = normalizedQueryCharacters(query)
        guard !queryLower.isEmpty else {
            return ScoredMatch(score: 1, matchedIndices: [])
        }

        let targetLower = Array(target.lowercased())
        let targetOrig = Array(target)

        // Pre-filter: all query characters must exist in target
        if !passesCharacterFrequencyCheck(query: queryLower, target: targetLower) {
            return nil
        }

        // Extract filename portion
        let filenameStart = filenameStartIndex(in: targetLower)
        let filenameLower = Array(targetLower[filenameStart...])

        // Fast-path: contiguous substring matches (highest scores)
        if let substringResult = substringMatch(
            queryLower: queryLower,
            targetLower: targetLower,
            filenameLower: filenameLower,
            filenameStart: filenameStart
        ) {
            return substringResult
        }

        // Acronym bonus check
        let acronymBonus = acronymScore(queryLower: queryLower, targetLower: targetLower, targetOrig: targetOrig)

        // DP fuzzy scoring
        guard let dpResult = dpScore(
            queryLower: queryLower,
            targetLower: targetLower,
            targetOrig: targetOrig,
            filenameStart: filenameStart
        ) else {
            return nil
        }

        // Require a minimum match quality — reject if DP score is too low
        // relative to query length (prevents garbage matches on long queries)
        let minAcceptableScore = queryLower.count * 3
        if dpResult.score + acronymBonus < minAcceptableScore {
            return nil
        }

        // Bigram cosine similarity as secondary signal
        let bigramSim = bigramSimilarity(query: queryLower, target: targetLower)

        let combinedScore = Int(Double(dpResult.score + acronymBonus) * 0.85 + bigramSim * 200 * 0.15)

        return ScoredMatch(score: max(combinedScore, 1), matchedIndices: dpResult.matchedIndices)
    }

    private static func normalizedQueryCharacters(_ query: String) -> [Character] {
        query.lowercased().filter { !isQuerySeparator($0) }
    }

    private static func isQuerySeparator(_ character: Character) -> Bool {
        character.isWhitespace
            || character == "-"
            || character == "_"
            || character == "."
            || character == "/"
            || character == "+"
    }

    // MARK: - Character frequency pre-filter

    private static func passesCharacterFrequencyCheck(query: [Character], target: [Character]) -> Bool {
        var targetFreq: [Character: Int] = [:]
        for ch in target {
            targetFreq[ch, default: 0] += 1
        }
        var queryFreq: [Character: Int] = [:]
        for ch in query {
            queryFreq[ch, default: 0] += 1
        }
        for (ch, count) in queryFreq where (targetFreq[ch] ?? 0) < count {
            return false
        }
        return true
    }

    // MARK: - Filename start index

    private static func filenameStartIndex(in target: [Character]) -> Int {
        if let lastSlash = target.lastIndex(of: "/") {
            return lastSlash + 1
        }
        return 0
    }

    // MARK: - Contiguous substring matching (fast path)

    private static func substringMatch(
        queryLower: [Character],
        targetLower: [Character],
        filenameLower: [Character],
        filenameStart: Int
    ) -> ScoredMatch? {
        let queryStr = String(queryLower)
        let filenameStr = String(filenameLower)
        let targetStr = String(targetLower)

        // Exact filename match
        if filenameStr == queryStr {
            let indices = Array(filenameStart..<(filenameStart + queryLower.count))
            return ScoredMatch(score: 10000 + max(0, 500 - targetLower.count), matchedIndices: indices)
        }

        // Filename starts with query
        if filenameStr.hasPrefix(queryStr) {
            let indices = Array(filenameStart..<(filenameStart + queryLower.count))
            return ScoredMatch(score: 5000 + max(0, 500 - targetLower.count), matchedIndices: indices)
        }

        // Filename contains query
        if let range = filenameStr.range(of: queryStr) {
            let offset = filenameStr.distance(from: filenameStr.startIndex, to: range.lowerBound)
            let start = filenameStart + offset
            let indices = Array(start..<(start + queryLower.count))
            return ScoredMatch(
                score: 3000 + max(0, 200 - offset) + max(0, 200 - targetLower.count),
                matchedIndices: indices
            )
        }

        // Full path contains query
        if let range = targetStr.range(of: queryStr) {
            let offset = targetStr.distance(from: targetStr.startIndex, to: range.lowerBound)
            let indices = Array(offset..<(offset + queryLower.count))
            return ScoredMatch(
                score: 1500 + max(0, 200 - offset) + max(0, 200 - targetLower.count),
                matchedIndices: indices
            )
        }

        return nil
    }

    // MARK: - Acronym scoring

    private static func acronymScore(
        queryLower: [Character],
        targetLower: [Character],
        targetOrig: [Character]
    ) -> Int {
        // Extract initials: characters after boundaries (/, ., -, _, camelCase)
        var initials: [Int] = [] // indices of boundary characters
        for i in targetLower.indices {
            if i == 0 {
                initials.append(i)
            } else if targetLower[i - 1] == "/" || targetLower[i - 1] == "." ||
                      targetLower[i - 1] == "-" || targetLower[i - 1] == "_" {
                initials.append(i)
            } else if i < targetOrig.count && targetOrig[i].isUppercase && !targetOrig[i - 1].isUppercase {
                initials.append(i)
            }
        }

        // Check if query is a subsequence of the initials
        var qi = 0
        for idx in initials {
            guard qi < queryLower.count else { break }
            if idx < targetLower.count && targetLower[idx] == queryLower[qi] {
                qi += 1
            }
        }

        if qi == queryLower.count {
            return 500
        }
        return 0
    }

    // MARK: - DP scoring (Smith-Waterman inspired)

    /// Find the best score for matching query char `i` at target position `j`,
    /// considering consecutive and non-consecutive prior matches.
    private static func bestMatchScore(
        i: Int, j: Int,
        d: [[Int]], bonus: Int,
        targetLower: [Character]
    ) -> (score: Int, prevJ: Int) {
        let minVal = Int.min / 2
        var bestScore = minVal
        var bestPrev = -1

        // Option 1: consecutive match
        if j > 0 && d[i - 1][j - 1] > minVal {
            let consecutiveScore = d[i - 1][j - 1] + bonus + 12
            if consecutiveScore > bestScore {
                bestScore = consecutiveScore
                bestPrev = j - 1
            }
        }

        // Option 2: non-consecutive match with gap penalty
        guard j > 0 else { return (bestScore, bestPrev) }
        for k in stride(from: j - 1, through: max(0, i - 1), by: -1) {
            guard d[i - 1][k] > minVal else { continue }
            let gapPenalty = gapCost(from: k, to: j, targetLower: targetLower)
            let gapScore = d[i - 1][k] + bonus - gapPenalty
            if gapScore > bestScore { bestScore = gapScore; bestPrev = k }
            if j - k - 1 > 20 { break }
        }
        return (bestScore, bestPrev)
    }

    /// Backtrack through the DP `prev` table to reconstruct matched target indices.
    private static func backtrackIndices(prev: [[Int]], m: Int, bestJ: Int) -> [Int]? {
        var indices: [Int] = []
        var j = bestJ
        for i in stride(from: m - 1, through: 0, by: -1) {
            indices.append(j)
            if i > 0 {
                j = prev[i][j]
                if j < 0 { return nil }
            }
        }
        indices.reverse()
        return indices
    }

    private static func dpScore(
        queryLower: [Character],
        targetLower: [Character],
        targetOrig: [Character],
        filenameStart: Int
    ) -> ScoredMatch? {
        let m = queryLower.count
        let n = targetLower.count
        let minVal = Int.min / 2

        var d = Array(repeating: Array(repeating: minVal, count: n), count: m)
        var s = Array(repeating: Array(repeating: 0, count: n), count: m)
        var prev = Array(repeating: Array(repeating: -1, count: n), count: m)

        for j in 0..<n {
            guard targetLower[j] == queryLower[0] else {
                s[0][j] = j > 0 ? s[0][j - 1] : 0; continue
            }
            let bonus = boundaryBonus(at: j, targetLower: targetLower, targetOrig: targetOrig, filenameStart: filenameStart)
            d[0][j] = bonus
            s[0][j] = j > 0 ? max(s[0][j - 1], d[0][j]) : d[0][j]
        }

        for i in 1..<m {
            for j in i..<n {
                guard targetLower[j] == queryLower[i] else {
                    s[i][j] = j > 0 ? s[i][j - 1] : minVal; continue
                }
                let bonus = boundaryBonus(at: j, targetLower: targetLower, targetOrig: targetOrig, filenameStart: filenameStart)
                let (score, prevJ) = bestMatchScore(i: i, j: j, d: d, bonus: bonus, targetLower: targetLower)
                d[i][j] = score
                prev[i][j] = prevJ
                s[i][j] = j > 0 ? max(s[i][j - 1], d[i][j]) : d[i][j]
            }
        }

        var bestJ = -1
        var bestTotal = minVal
        for j in (m - 1)..<n where d[m - 1][j] > bestTotal {
            bestTotal = d[m - 1][j]; bestJ = j
        }
        guard bestJ >= 0, bestTotal > minVal else { return nil }
        guard let indices = backtrackIndices(prev: prev, m: m, bestJ: bestJ) else { return nil }

        let lengthBonus = max(0, 50 - n / 3)
        let firstMatch = indices[0]
        let startBonus = firstMatch >= filenameStart
            ? max(0, 50 - (firstMatch - filenameStart))
            : max(0, 20 - firstMatch)

        return ScoredMatch(score: max(bestTotal + lengthBonus + startBonus, 1), matchedIndices: indices)
    }

    // MARK: - Boundary bonus for a match at position j

    private static func boundaryBonus(
        at j: Int,
        targetLower: [Character],
        targetOrig: [Character],
        filenameStart: Int
    ) -> Int {
        var bonus = 1 // base match point

        let isBoundary: Bool
        if j == 0 {
            isBoundary = true
        } else {
            let prevChar = targetLower[j - 1]
            isBoundary = prevChar == "/" || prevChar == "." || prevChar == "-" || prevChar == "_"
        }

        let isCamelCase = j > 0 && j < targetOrig.count && targetOrig[j].isUppercase && !targetOrig[j - 1].isUppercase

        if j == filenameStart {
            bonus += 25 // first char of filename
        }

        if isBoundary {
            let base = targetLower[j > 0 ? j - 1 : j] == "/" ? 20 : 15
            bonus += j >= filenameStart ? Int(Double(base) * 1.5) : base
        } else if isCamelCase {
            bonus += j >= filenameStart ? Int(15.0 * 1.5) : 15
        }

        if j >= filenameStart {
            bonus += 5
        }

        if j == 0 {
            bonus += 10
        }

        return bonus
    }

    // MARK: - Gap cost (lighter across path separators)

    private static func gapCost(from start: Int, to end: Int, targetLower: [Character]) -> Int {
        let gap = end - start - 1
        guard gap > 0 else { return 0 }

        // Check if gap spans a path separator — lighter penalty
        var crossesSeparator = false
        for k in (start + 1)..<end {
            if targetLower[k] == "/" || targetLower[k] == "." || targetLower[k] == "-" || targetLower[k] == "_" {
                crossesSeparator = true
                break
            }
        }

        if crossesSeparator {
            // Light penalty for gaps across boundaries (key for smushed path queries)
            return gap / 2
        } else {
            // Heavier penalty for mid-word gaps
            return gap
        }
    }

    // MARK: - Bigram cosine similarity

    static func bigramSimilarity(query: [Character], target: [Character]) -> Double {
        guard query.count >= 2, target.count >= 2 else { return 0 }

        var queryBigrams: [String: Int] = [:]
        for i in 0..<(query.count - 1) {
            let bigram = String([query[i], query[i + 1]])
            queryBigrams[bigram, default: 0] += 1
        }

        var targetBigrams: [String: Int] = [:]
        for i in 0..<(target.count - 1) {
            let bigram = String([target[i], target[i + 1]])
            targetBigrams[bigram, default: 0] += 1
        }

        // Cosine similarity
        var dotProduct = 0.0
        var queryNorm = 0.0
        var targetNorm = 0.0

        for (bigram, qCount) in queryBigrams {
            let tCount = targetBigrams[bigram] ?? 0
            dotProduct += Double(qCount * tCount)
            queryNorm += Double(qCount * qCount)
        }
        for (_, tCount) in targetBigrams {
            targetNorm += Double(tCount * tCount)
        }

        guard queryNorm > 0, targetNorm > 0 else { return 0 }
        return dotProduct / (queryNorm.squareRoot() * targetNorm.squareRoot())
    }
}
