import Foundation

// MARK: - Coordinated tombstone garbage collection

extension TextCRDT {

    /// Remove tombstones that all peers have seen and that are not referenced
    /// as origins by any surviving item.
    ///
    /// The `safeVector` represents the minimum state vector across all connected peers.
    /// A tombstone is safe to remove when:
    /// 1. Its OpId range is within the safe vector (all peers have seen it)
    /// 2. No surviving (non-GC-eligible) item references it as `originLeft`
    ///
    /// - Parameter safeVector: Map of site → minimum counter seen by all peers.
    /// - Returns: Number of items removed.
    @discardableResult
    public mutating func gc(safeVector: [String: UInt64]) -> Int {
        // Phase 1: identify GC-eligible items by safe vector
        var eligible = Set<Int>()
        for i in 0..<items.count {
            let item = items[i]
            guard item.isFullyDeleted else { continue }
            guard let safeClock = safeVector[item.id.site] else { continue }
            let maxCounter = item.id.counter + UInt64(item.length) - 1
            if maxCounter <= safeClock {
                eligible.insert(i)
            }
        }

        if eligible.isEmpty { return 0 }

        // Phase 2: check that no surviving item references a GC-eligible item as origin.
        // An item is "surviving" if it's NOT in the eligible set.
        var referencedIds = Set<String>()
        for i in 0..<items.count where !eligible.contains(i) && items[i].originLeft != nil {
            referencedIds.insert(items[i].originLeft!.stringKey)
        }

        // Remove items from eligible set if they contain a referenced OpId
        let safeToRemove = eligible.filter { i in
            let item = items[i]
            return !(0..<item.length).contains { offset in
                referencedIds.contains(item.opIdAt(offset: offset).stringKey)
            }
        }

        if safeToRemove.isEmpty { return 0 }

        // Phase 3: remove in reverse index order to preserve indices
        let sortedIndices = safeToRemove.sorted(by: >)
        for i in sortedIndices {
            items.remove(at: i)
        }

        compactAllItems()
        return safeToRemove.count
    }

    /// Update the GC epoch after a coordinated GC round.
    public mutating func setGCEpoch(_ epoch: Int) {
        gcEpoch = epoch
    }

    /// Prune the operation log, keeping only ops newer than the safe vector.
    /// Call after GC to reduce memory usage.
    public mutating func pruneOpLog(safeVector: [String: UInt64]) {
        opLog.removeAll { op in
            guard let safeClock = safeVector[op.site] else { return false }
            return op.counter <= safeClock
        }
    }
}
