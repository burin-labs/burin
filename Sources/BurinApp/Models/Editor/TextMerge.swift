//
//  TextMerge.swift
//  burin
//
//  Puts two changes to one text together. Everything either side inserted is
//  kept; what either side deleted is gone.
//

import Foundation

enum TextMerge {
    /// `mine` and `theirs` both started from `base`. Where both inserted at one
    /// place, theirs comes first. If one side changed a line that the other
    /// removed or replaced along with its neighbors, both sides' whole lines are
    /// kept, so that no piece of one ends up inside the other. With `yielding`,
    /// a change of mine that touches one of theirs is dropped instead.
    static func merge(base: String, mine: String, theirs: String, yielding: Bool = false) -> String {
        let base = Array(base.utf8)
        var theirs = changes(from: base, to: Array(theirs.utf8))
        var mine = changes(from: base, to: Array(mine.utf8))
        if yielding {
            mine.removeAll { change in theirs.contains { $0.range.touches(change.range) } }
        } else {
            let same = Set(theirs)
            mine.removeAll { !$0.range.isEmpty && same.contains($0) }
            keepWholeLines(&mine, &theirs, in: base)
        }
        return apply(theirs, mine, to: base)
    }

    /// The merge if the two sides changed different lines, else nil.
    static func mergeIfApart(base: String, mine: String, theirs: String) -> String? {
        let base = Array(base.utf8)
        let mine = changes(from: base, to: Array(mine.utf8))
        let theirs = changes(from: base, to: Array(theirs.utf8))
        var ahead = theirs[...]
        for change in mine {
            let range = lines(of: change.range, in: base)
            while let next = ahead.first, lines(of: next.range, in: base).upperBound < range.lowerBound { ahead.removeFirst() }
            if let next = ahead.first, lines(of: next.range, in: base).touches(range) { return nil }
        }
        return apply(theirs, mine, to: base)
    }

    /// The replacements that turn `old` into `new`, in UTF-16 units of `old`.
    static func replacements(from old: String, to new: String) -> [(range: NSRange, text: String)] {
        let bytes = Array(old.utf8)
        var byte = 0, unit = 0
        func units(upTo end: Int) -> Int {
            for value in bytes[byte..<end] where value & 0xC0 != 0x80 { unit += value >= 0xF0 ? 2 : 1 }
            byte = end
            return unit
        }
        return changes(from: bytes, to: Array(new.utf8)).map { change in
            let start = units(upTo: change.range.lowerBound)
            return (NSRange(location: start, length: units(upTo: change.range.upperBound) - start),
                    String(decoding: change.text, as: UTF8.self))
        }
    }

    struct Change: Hashable {
        /// UTF-8 offsets in the text both sides started from.
        var range: Range<Int>
        var text: ArraySlice<UInt8>
    }

    private static func keepWholeLines(_ mine: inout [Change], _ theirs: inout [Change], in base: [UInt8]) {
        var kept: (mine: [Change], theirs: [Change]) = ([], [])
        var mineLeft = mine[...], theirsLeft = theirs[...]
        while !mineLeft.isEmpty, !theirsLeft.isEmpty {
            // The changes of both sides that share lines, directly or through others.
            var end = 0
            var ours: [Change] = [], others: [Change] = []
            while true {
                let nextMine = mineLeft.first.map { lines(of: $0.range, in: base) }
                let nextTheirs = theirsLeft.first.map { lines(of: $0.range, in: base) }
                let isMine = (nextMine?.lowerBound ?? .max) <= (nextTheirs?.lowerBound ?? .max)
                guard let next = isMine ? nextMine : nextTheirs, ours.isEmpty && others.isEmpty || next.lowerBound < end else { break }
                end = max(end, next.upperBound)
                if isMine { ours.append(mineLeft.removeFirst()) } else { others.append(theirsLeft.removeFirst()) }
            }
            let isTangled = ours.contains { change in
                others.contains {
                    $0.range.touches(change.range) && (base[$0.range].contains(0x0A) || base[change.range].contains(0x0A))
                }
            }
            kept.mine += isTangled ? wholeLines(ours, in: base) : ours
            kept.theirs += isTangled ? wholeLines(others, in: base) : others
        }
        mine = kept.mine + mineLeft
        theirs = kept.theirs + theirsLeft
    }

    private static func wholeLines(_ changes: [Change], in base: [UInt8]) -> [Change] {
        var whole: [Change] = []
        for change in changes {
            let range = lines(of: change.range, in: base)
            if let last = whole.last, range.lowerBound < last.range.upperBound {
                // `last.text` ends with the rest of its last line, as it was in `base`.
                let text = last.text.dropLast(last.range.upperBound - change.range.lowerBound)
                whole[whole.count - 1] = Change(
                    range: last.range.lowerBound..<max(last.range.upperBound, range.upperBound),
                    text: text + change.text + base[change.range.upperBound..<range.upperBound])
            } else {
                whole.append(Change(range: range, text: base[range.lowerBound..<change.range.lowerBound]
                    + change.text + base[change.range.upperBound..<range.upperBound]))
            }
        }
        for index in whole.indices where whole[index].text.last.map({ $0 != 0x0A }) == true {
            whole[index].text.append(0x0A)
        }
        return whole
    }

    /// From the start of the first line touched to the end of the last.
    private static func lines(of range: Range<Int>, in text: [UInt8]) -> Range<Int> {
        let start = text[..<range.lowerBound].lastIndex(of: 0x0A).map { $0 + 1 } ?? 0
        if range.upperBound > start, !range.isEmpty, text[range.upperBound - 1] == 0x0A { return start..<range.upperBound }
        return start..<(text[range.upperBound...].firstIndex(of: 0x0A).map { $0 + 1 } ?? text.count)
    }

    private static func apply(_ first: [Change], _ second: [Change], to base: [UInt8]) -> String {
        // At one place: what was put before a word, then what replaced it.
        let ordered = (first.map { ($0, $0.range.isEmpty ? 0 : 2) } + second.map { ($0, $0.range.isEmpty ? 1 : 3) })
            .sorted { ($0.0.range.lowerBound, $0.1) < ($1.0.range.lowerBound, $1.1) }
        var merged: [UInt8] = []
        merged.reserveCapacity(base.count)
        /// The end of what has been copied or deleted so far.
        var position = 0
        for (change, _) in ordered {
            if change.range.lowerBound > position {
                merged += base[position..<change.range.lowerBound]
                position = change.range.lowerBound
            }
            merged += change.text
            position = max(position, change.range.upperBound)
        }
        merged += base[position...]
        return String(decoding: merged, as: UTF8.self)
    }

    /// What turns `old` into `new`, in order and apart.
    static func changes(from old: [UInt8], to new: [UInt8]) -> [Change] {
        // Most often one key was typed in a long text, so only the lines around
        // the stretch that differs are looked at one by one.
        guard let stretch = change(from: old, 0..<old.count, to: new, 0..<new.count)?.range else { return [] }
        let start = old[..<stretch.lowerBound].lastIndex(of: 0x0A).map { $0 + 1 } ?? 0
        let oldEnd = old[stretch.upperBound...].firstIndex(of: 0x0A).map { $0 + 1 } ?? old.count
        let newEnd = new.count - (old.count - oldEnd)
        var found: [Change] = []
        match(old, lineStarts(in: old, start..<oldEnd)[...], oldEnd, new, lineStarts(in: new, start..<newEnd)[...], newEnd, into: &found)
        return found
    }

    /// Lines are given by where they start; `oldEnd` and `newEnd` are where the
    /// last ones stop. Pairs the lines that occur once on each side, then does
    /// the same between the pairs, so the time stays close to the texts' length.
    private static func match(
        _ old: [UInt8], _ oldLines: ArraySlice<Int>, _ oldEnd: Int,
        _ new: [UInt8], _ newLines: ArraySlice<Int>, _ newEnd: Int,
        into found: inout [Change]
    ) {
        var oldLines = oldLines, newLines = newLines
        var oldEnd = oldEnd, newEnd = newEnd
        func oldLine(_ index: Int) -> ArraySlice<UInt8> {
            old[oldLines[index]..<(index + 1 < oldLines.endIndex ? oldLines[index + 1] : oldEnd)]
        }
        func newLine(_ index: Int) -> ArraySlice<UInt8> {
            new[newLines[index]..<(index + 1 < newLines.endIndex ? newLines[index + 1] : newEnd)]
        }
        while !oldLines.isEmpty, !newLines.isEmpty, oldLine(oldLines.startIndex) == newLine(newLines.startIndex) {
            // Keeps where the next line starts when this was the last one.
            if oldLines.count == 1 || newLines.count == 1 {
                let oldNext = oldLines.count == 1 ? oldEnd : oldLines[oldLines.startIndex + 1]
                let newNext = newLines.count == 1 ? newEnd : newLines[newLines.startIndex + 1]
                if oldNext < oldEnd || newNext < newEnd {
                    found.append(Change(range: oldNext..<oldEnd, text: new[newNext..<newEnd]))
                }
                return
            }
            oldLines.removeFirst()
            newLines.removeFirst()
        }
        while let oldLast = oldLines.last, let newLast = newLines.last,
              oldLine(oldLines.endIndex - 1) == newLine(newLines.endIndex - 1) {
            oldEnd = oldLast
            newEnd = newLast
            oldLines.removeLast()
            newLines.removeLast()
        }
        guard let oldStart = oldLines.first, let newStart = newLines.first else {
            // One side has no lines left here: lines were added or removed.
            let range = (oldLines.first ?? oldEnd)..<oldEnd
            let text = new[(newLines.first ?? newEnd)..<newEnd]
            if !range.isEmpty || !text.isEmpty { found.append(Change(range: range, text: text)) }
            return
        }

        var pairs = uniquePairs(oldLines.indices.map { ($0, oldLine($0)) }, newLines.indices.map { ($0, newLine($0)) })
        if pairs.isEmpty {
            // A formatter moves lines sideways more than anything else.
            pairs = uniquePairs(
                oldLines.indices.map { ($0, oldLine($0).filter { $0 > 0x20 }[...]) }.filter { !$1.isEmpty },
                newLines.indices.map { ($0, newLine($0).filter { $0 > 0x20 }[...]) }.filter { !$1.isEmpty })
        }
        guard !pairs.isEmpty else {
            if let change = change(from: old, oldStart..<oldEnd, to: new, newStart..<newEnd) { found.append(change) }
            return
        }
        var oldFrom = oldLines.startIndex, newFrom = newLines.startIndex
        for (oldIndex, newIndex) in pairs {
            match(old, oldLines[oldFrom..<oldIndex], oldLines[oldIndex],
                  new, newLines[newFrom..<newIndex], newLines[newIndex], into: &found)
            let oldLine = oldLine(oldIndex), newLine = newLine(newIndex)
            if let change = change(from: old, oldLine.startIndex..<oldLine.endIndex, to: new, newLine.startIndex..<newLine.endIndex) {
                found.append(change)
            }
            oldFrom = oldIndex + 1
            newFrom = newIndex + 1
        }
        match(old, oldLines[oldFrom...], oldEnd, new, newLines[newFrom...], newEnd, into: &found)
    }

    /// The most lines that occur once on each side and stand in the same order.
    private static func uniquePairs(
        _ old: [(Int, ArraySlice<UInt8>)], _ new: [(Int, ArraySlice<UInt8>)]
    ) -> [(Int, Int)] {
        // -1 marks a line seen more than once.
        let oldPlace = Dictionary(old.map { ($1, $0) }) { _, _ in -1 }
        let newPlace = Dictionary(new.map { ($1, $0) }) { _, _ in -1 }
        let candidates = old.compactMap { index, line -> (Int, Int)? in
            guard oldPlace[line] == index, let other = newPlace[line], other >= 0 else { return nil }
            return (index, other)
        }
        // Longest rising run of the second numbers.
        var tails: [Int] = []
        var previous = [Int?](repeating: nil, count: candidates.count)
        for (index, candidate) in candidates.enumerated() {
            var low = 0, high = tails.count
            while low < high {
                let middle = (low + high) / 2
                if candidates[tails[middle]].1 < candidate.1 { low = middle + 1 } else { high = middle }
            }
            previous[index] = low > 0 ? tails[low - 1] : nil
            if low == tails.count { tails.append(index) } else { tails[low] = index }
        }
        var run: [(Int, Int)] = []
        var next = tails.last
        while let index = next {
            run.append(candidates[index])
            next = previous[index]
        }
        return run.reversed()
    }

    /// The one stretch in which two pieces differ. It never parts a character,
    /// or a CR from its LF.
    private static func change(
        from old: [UInt8], _ oldRange: Range<Int>, to new: [UInt8], _ newRange: Range<Int>
    ) -> Change? {
        let shorter = min(oldRange.count, newRange.count)
        var head = 0
        while head < shorter, old[oldRange.lowerBound + head] == new[newRange.lowerBound + head] { head += 1 }
        guard head < max(oldRange.count, newRange.count) else { return nil }
        var tail = 0
        while tail < shorter - head, old[oldRange.upperBound - 1 - tail] == new[newRange.upperBound - 1 - tail] { tail += 1 }
        while head > 0, isInside(old, oldRange.lowerBound + head) || isInside(new, newRange.lowerBound + head) { head -= 1 }
        while tail > 0, isInside(old, oldRange.upperBound - tail) || isInside(new, newRange.upperBound - tail) { tail -= 1 }
        return Change(
            range: (oldRange.lowerBound + head)..<(oldRange.upperBound - tail),
            text: new[(newRange.lowerBound + head)..<(newRange.upperBound - tail)]
        )
    }

    private static func isInside(_ text: [UInt8], _ index: Int) -> Bool {
        guard index > 0, index < text.count else { return false }
        return text[index] & 0xC0 == 0x80 || (text[index] == 0x0A && text[index - 1] == 0x0D)
    }

    private static func lineStarts(in text: [UInt8], _ range: Range<Int>) -> [Int] {
        var starts = range.isEmpty ? [] : [range.lowerBound]
        for index in range where text[index] == 0x0A && index + 1 < range.upperBound { starts.append(index + 1) }
        return starts
    }
}

private extension Range<Int> {
    /// Also when they only meet, or an insertion is at the other's edge.
    func touches(_ other: Range<Int>) -> Bool {
        lowerBound <= other.upperBound && other.lowerBound <= upperBound
    }
}
