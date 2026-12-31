//
//  PathFuzzyScorer.swift
//  burin
//
//  Smith-Waterman-inspired DP fuzzy scorer with path/camelCase boundary awareness.
//  Handles smushed path segments ("srccompfoo" → "src/components/Foo.tsx"),
//  acronyms ("CSR" → "CommandSafetyRunner.swift"), and general subsequence matching.
//
//  Everything that depends only on the path is computed once, in
//  `PathFuzzyIndex`. Scoring a query then reads flat integer arrays and
//  allocates nothing per path, so a whole project ranks within a frame.
//

import Foundation

// MARK: - Index

/// A list of paths prepared for repeated scoring.
///
/// Each path is stored as one integer per lowercased `Character`: the ASCII
/// code, or an identifier assigned to a non-ASCII character. Positions are
/// therefore `Character` offsets, which is what match highlighting uses.
struct PathFuzzyIndex: Sendable {
    typealias Unit = UInt32

    struct Entry: Sendable {
        let start: Int
        let count: Int
        let filenameStart: Int
        /// Where the filename ends once its extension is removed.
        let stemEnd: Int
        /// `Character` count of the path as written.
        let length: Int
        /// One bit per character class present, to reject most paths at once.
        let characterMask: UInt64
        /// Sum of squared bigram counts: the path's side of cosine similarity.
        let bigramSquares: Int
    }

    /// A query in the index's units. `nil` from `prepare` means the query has a
    /// character that no indexed path contains.
    struct Query: Sendable {
        let units: [Unit]
        let characterMask: UInt64
        /// Adjacent pairs, repeats included.
        let bigrams: [(first: Unit, second: Unit)]
        let bigramSquares: Int
    }

    private(set) var entries: [Entry] = []
    private(set) var units: [Unit] = []
    /// What matching each position earns. The high bit marks a word start.
    private(set) var positions: [UInt8] = []
    /// Seeded with ASCII, because a few other characters are canonically equal
    /// to an ASCII one.
    private var characterIDs = asciiIDs

    static let wordStart: UInt8 = 0x80
    private static let asciiIDs = Dictionary(
        uniqueKeysWithValues: (UInt8(0)..<128).map { (Character(UnicodeScalar($0)), Unit($0)) }
    )

    init(paths: [String]) {
        entries.reserveCapacity(paths.count)
        units.reserveCapacity(paths.count * 64)
        positions.reserveCapacity(paths.count * 64)
        for path in paths { append(path) }
    }

    static func isSeparator(_ unit: Unit) -> Bool {
        unit == 0x2F || unit == 0x2E || unit == 0x2D || unit == 0x5F // / . - _
    }

    func prepare(_ characters: some Sequence<Character>) -> Query? {
        var queryUnits: [Unit] = []
        for character in characters {
            guard let unit = Self.asciiUnit(character) ?? characterIDs[character] else { return nil }
            queryUnits.append(unit)
        }
        let bigrams = zip(queryUnits, queryUnits.dropFirst()).map { (first: $0, second: $1) }
        return Query(
            units: queryUnits,
            characterMask: queryUnits.reduce(0) { $0 | Self.maskBit($1) },
            bigrams: bigrams,
            bigramSquares: bigrams.reduce(0) { sum, bigram in
                sum + bigrams.count { $0 == bigram }
            }
        )
    }

    // MARK: Building

    private mutating func append(_ path: String) {
        let start = units.count
        // Uppercase flags follow the path as written. Its lowercased form can
        // differ in length for a few scripts, so positions are paired by offset.
        var uppercase: [Bool] = []
        let length: Int
        // A carriage return can join the next byte into one `Character`.
        if path.utf8.allSatisfy({ $0 < 0x80 && $0 != 0x0D }) {
            length = path.utf8.count
            uppercase.reserveCapacity(length)
            for byte in path.utf8 {
                let isUpper = byte >= 0x41 && byte <= 0x5A
                uppercase.append(isUpper)
                units.append(Unit(isUpper ? byte | 0x20 : byte))
            }
        } else {
            uppercase = path.map(\.isUppercase)
            length = uppercase.count
            for character in path.lowercased() { units.append(unit(for: character)) }
        }

        let count = units.count - start
        var filenameStart = 0
        var mask: UInt64 = 0
        for offset in 0..<count {
            let unit = units[start + offset]
            mask |= Self.maskBit(unit)
            if unit == 0x2F { filenameStart = offset + 1 }
        }
        for offset in 0..<count {
            positions.append(position(offset, start: start, filenameStart: filenameStart, uppercase: uppercase))
        }

        let stem = ((path.lowercased() as NSString).lastPathComponent as NSString).deletingPathExtension
        entries.append(Entry(
            start: start,
            count: count,
            filenameStart: filenameStart,
            stemEnd: min(count, filenameStart + stem.count),
            length: length,
            characterMask: mask,
            bigramSquares: bigramSquares(start: start, count: count)
        ))
    }

    private func position(_ offset: Int, start: Int, filenameStart: Int, uppercase: [Bool]) -> UInt8 {
        let inFilename = offset >= filenameStart
        var bonus: UInt8 = 1 // base match point
        var isWordStart = true

        if offset == filenameStart {
            bonus += 25 // first char of filename
        }
        let previous = units[start + max(0, offset - 1)]
        if offset == 0 || Self.isSeparator(previous) {
            // One and a half times as much inside the filename.
            bonus += previous == 0x2F ? (inFilename ? 30 : 20) : (inFilename ? 22 : 15)
        } else if offset < uppercase.count && uppercase[offset] && !uppercase[offset - 1] {
            bonus += inFilename ? 22 : 15
        } else {
            isWordStart = false
        }
        if inFilename { bonus += 5 }
        if offset == 0 { bonus += 10 }
        return isWordStart ? bonus | Self.wordStart : bonus
    }

    /// Every bigram pairs with itself, and each equal pair counts twice.
    private func bigramSquares(start: Int, count: Int) -> Int {
        guard count >= 2 else { return 0 }
        var equalPairs = 0
        units.withUnsafeBufferPointer { units in
            for left in start..<(start + count - 1) {
                let first = units[left], second = units[left + 1]
                for right in (left + 1)..<max(left + 1, start + count - 1)
                where units[right] == first && units[right + 1] == second {
                    equalPairs += 1
                }
            }
        }
        return count - 1 + 2 * equalPairs
    }

    private mutating func unit(for character: Character) -> Unit {
        if let ascii = Self.asciiUnit(character) { return ascii }
        if let known = characterIDs[character] { return known }
        let id = Unit(characterIDs.count)
        characterIDs[character] = id
        return id
    }

    private static func asciiUnit(_ character: Character) -> Unit? {
        let scalars = character.unicodeScalars
        guard let scalar = scalars.first, scalar.isASCII, scalars.count == 1 else { return nil }
        return scalar.value
    }

    private static func maskBit(_ unit: Unit) -> UInt64 {
        switch unit {
        case 0x61...0x7A: return 1 << UInt64(unit - 0x61)
        case 0x30...0x39: return 1 << UInt64(26 + unit - 0x30)
        default: return 1 << UInt64(36 + unit % 28)
        }
    }
}

// MARK: - Scorer

/// Scores indexed paths against one query, reusing its working storage.
struct PathFuzzyScorer {

    struct ScoredMatch {
        let score: Int
        let matchedIndices: [Int]
    }

    /// One way to match a query prefix, ending at `position`.
    private struct Cell {
        let position: Int
        let score: Int
        let previous: Int
    }

    private enum Placement {
        case none
        case contiguous(start: Int)
        case scattered(lastCell: Int)
    }

    private var cells: [Cell] = []
    private var placement = Placement.none

    /// Score a single path. Rank many paths through one `PathFuzzyIndex`.
    static func score(query: String, target: String) -> ScoredMatch? {
        let index = PathFuzzyIndex(paths: [target])
        guard let prepared = index.prepare(normalizedQueryCharacters(query)) else { return nil }
        var scorer = PathFuzzyScorer()
        guard let score = scorer.score(prepared, entry: index.entries[0], in: index) else { return nil }
        return ScoredMatch(score: score, matchedIndices: scorer.matchedIndices(for: prepared))
    }

    static func normalizedQueryCharacters(_ query: String) -> [Character] {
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

    mutating func score(_ query: PathFuzzyIndex.Query, entry: PathFuzzyIndex.Entry, in index: PathFuzzyIndex) -> Int? {
        placement = .none
        guard !query.units.isEmpty else { return 1 }
        guard query.characterMask & ~entry.characterMask == 0 else { return nil }

        if let score = substringScore(query.units, entry: entry, in: index) { return score }

        guard let alignment = alignmentScore(query.units, entry: entry, in: index) else { return nil }
        let matchScore = alignment + acronymScore(query.units, entry: entry, in: index)
        // Require a minimum match quality — reject if the score is too low
        // relative to query length (prevents garbage matches on long queries)
        guard matchScore >= query.units.count * 3 else { return nil }

        // Bigram cosine similarity as secondary signal
        let similarity = bigramSimilarity(query, entry: entry, in: index)
        return max(Int(Double(matchScore) * 0.85 + similarity * 200 * 0.15), 1)
    }

    /// `Character` offsets matched by the last successful `score` call.
    func matchedIndices(for query: PathFuzzyIndex.Query) -> [Int] {
        switch placement {
        case .none:
            return []
        case .contiguous(let start):
            return Array(start..<(start + query.units.count))
        case .scattered(let lastCell):
            var indices: [Int] = []
            var cell = lastCell
            while cell >= 0 {
                indices.append(cells[cell].position)
                cell = cells[cell].previous
            }
            return indices.reversed()
        }
    }

    // MARK: - Contiguous substring matching (highest scores)

    private mutating func substringScore(
        _ query: [PathFuzzyIndex.Unit], entry: PathFuzzyIndex.Entry, in index: PathFuzzyIndex
    ) -> Int? {
        if let start = index.firstOccurrence(of: query, in: entry, from: entry.filenameStart) {
            placement = .contiguous(start: start)
            let offset = start - entry.filenameStart
            if offset > 0 { return 3000 + max(0, 200 - offset) + max(0, 200 - entry.count) }
            let isWholeFilename = entry.filenameStart + query.count == entry.count
            return (isWholeFilename ? 10000 : 5000) + max(0, 500 - entry.count)
        }
        if let start = index.firstOccurrence(of: query, in: entry, from: 0) {
            placement = .contiguous(start: start)
            return 1500 + max(0, 200 - start) + max(0, 200 - entry.count)
        }
        return nil
    }

    // MARK: - Acronym scoring

    /// A flat bonus when the query is a subsequence of the word starts.
    private func acronymScore(
        _ query: [PathFuzzyIndex.Unit], entry: PathFuzzyIndex.Entry, in index: PathFuzzyIndex
    ) -> Int {
        var matched = 0
        for offset in entry.start..<(entry.start + entry.count)
        where index.positions[offset] & PathFuzzyIndex.wordStart != 0 && index.units[offset] == query[matched] {
            matched += 1
            if matched == query.count { return 500 }
        }
        return 0
    }

    // MARK: - DP scoring (Smith-Waterman inspired)

    /// The best in-order placement of the query's characters. Row `i` holds a
    /// cell for each position where character `i` can follow the row before it.
    private mutating func alignmentScore(
        _ query: [PathFuzzyIndex.Unit], entry: PathFuzzyIndex.Entry, in index: PathFuzzyIndex
    ) -> Int? {
        cells.removeAll(keepingCapacity: true)
        var previousRow = 0..<0
        for (row, unit) in query.enumerated() {
            let rowStart = cells.count
            // Cells of the previous row before this index end left of `position`.
            var reachable = previousRow.lowerBound
            var lastSeparator = -1
            for position in 0..<entry.count {
                let candidate = index.units[entry.start + position]
                if candidate == unit {
                    let bonus = Int(index.positions[entry.start + position] & ~PathFuzzyIndex.wordStart)
                    if row == 0 {
                        cells.append(Cell(position: position, score: bonus, previous: -1))
                    } else {
                        while reachable < previousRow.upperBound, cells[reachable].position < position { reachable += 1 }
                        if let cell = bestCell(
                            at: position, bonus: bonus, after: previousRow.lowerBound..<reachable, lastSeparator: lastSeparator
                        ) {
                            cells.append(cell)
                        }
                    }
                }
                if PathFuzzyIndex.isSeparator(candidate) { lastSeparator = position }
            }
            previousRow = rowStart..<cells.count
            guard !previousRow.isEmpty else { return nil }
        }

        var best = previousRow.lowerBound
        for cell in previousRow where cells[cell].score > cells[best].score { best = cell }
        placement = .scattered(lastCell: best)

        var first = best
        while cells[first].previous >= 0 { first = cells[first].previous }
        let firstMatch = cells[first].position
        let lengthBonus = max(0, 50 - entry.count / 3)
        let startBonus = firstMatch >= entry.filenameStart
            ? max(0, 50 - (firstMatch - entry.filenameStart))
            : max(0, 20 - firstMatch)
        return max(cells[best].score + lengthBonus + startBonus, 1)
    }

    /// Extend the best earlier cell, nearest first. A run of consecutive
    /// matches earns more. A gap costs its length, or half that when it crosses
    /// a separator, which is key for smushed path queries.
    private func bestCell(at position: Int, bonus: Int, after candidates: Range<Int>, lastSeparator: Int) -> Cell? {
        var best: Cell?
        for candidate in candidates.reversed() {
            let previous = cells[candidate]
            let gap = position - previous.position - 1
            let gain = gap == 0 ? 12 : -(lastSeparator > previous.position ? gap / 2 : gap)
            let score = previous.score + bonus + gain
            if best.map({ score > $0.score }) ?? true {
                best = Cell(position: position, score: score, previous: candidate)
            }
            if gap > 20 { break }
        }
        return best
    }

    // MARK: - Bigram cosine similarity

    private func bigramSimilarity(
        _ query: PathFuzzyIndex.Query, entry: PathFuzzyIndex.Entry, in index: PathFuzzyIndex
    ) -> Double {
        guard query.bigramSquares > 0, entry.bigramSquares > 0 else { return 0 }
        var dotProduct = 0
        for offset in entry.start..<(entry.start + entry.count - 1) {
            for bigram in query.bigrams
            where index.units[offset] == bigram.first && index.units[offset + 1] == bigram.second {
                dotProduct += 1
            }
        }
        return Double(dotProduct)
            / (Double(query.bigramSquares).squareRoot() * Double(entry.bigramSquares).squareRoot())
    }
}

// MARK: - Substring search

extension PathFuzzyIndex {
    func matches(_ query: [Unit], in entry: Entry, at offset: Int) -> Bool {
        guard offset + query.count <= entry.count else { return false }
        for position in query.indices where units[entry.start + offset + position] != query[position] { return false }
        return true
    }

    func firstOccurrence(of query: [Unit], in entry: Entry, from offset: Int) -> Int? {
        guard let first = query.first, offset + query.count <= entry.count else { return nil }
        for candidate in offset...(entry.count - query.count)
        where units[entry.start + candidate] == first && matches(query, in: entry, at: candidate) {
            return candidate
        }
        return nil
    }
}
