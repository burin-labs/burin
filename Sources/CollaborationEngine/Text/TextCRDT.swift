import Foundation

/// A collaborative text document backed by a YATA-based sequence CRDT.
///
/// Each replica maintains its own copy and applies both local and remote operations.
/// Convergence is guaranteed: all replicas that have seen the same set of operations
/// will produce the same text, regardless of operation arrival order.
public struct TextCRDT: Codable, Sendable {
    /// Ordered sequence of text items (the CRDT state).
    public internal(set) var items: [TextItem]

    /// Local Lamport clock counter.
    public internal(set) var clock: LamportClock

    /// This replica's unique site identifier.
    public let site: SiteID

    /// State vector: max counter seen from each site.
    public internal(set) var stateVector: [String: UInt64]

    /// All operations generated or received, for sync.
    public internal(set) var opLog: [TextOp]

    /// Current GC epoch (for coordinated tombstone collection).
    public internal(set) var gcEpoch: Int

    public init(site: SiteID) {
        self.items = []
        self.clock = LamportClock(0)
        self.site = site
        self.stateVector = [site.value: 0]
        self.opLog = []
        self.gcEpoch = 0
    }

    /// The current visible text (non-deleted content concatenated).
    public var text: String {
        items.filter { !$0.isFullyDeleted }
             .map { $0.content }
             .joined()
    }

    /// Number of visible characters.
    public var visibleLength: Int {
        items.reduce(0) { $0 + $1.visibleLength }
    }

    /// Total item count (including tombstoned items).
    public var itemCount: Int { items.count }

    /// Number of fully deleted items (tombstones).
    public var tombstoneCount: Int {
        items.count(where: { $0.isFullyDeleted })
    }

    // MARK: - Local edits

    /// Insert text at a visible character position. Returns the op to broadcast.
    public mutating func insert(at visibleIndex: Int, text: String) -> TextOp {
        guard !text.isEmpty else {
            fatalError("Cannot insert empty text")
        }
        let insertionIndex = min(max(visibleIndex, 0), visibleLength)

        let leftId: OpId?
        let rightId: OpId?

        if items.isEmpty {
            leftId = nil
            rightId = nil
        } else if insertionIndex == 0 {
            leftId = nil
            rightId = firstVisibleOpId()
        } else if insertionIndex >= visibleLength {
            leftId = lastVisibleOpId()
            rightId = nil
        } else {
            let (leftIdx, rightIdx) = visibleBoundary(at: insertionIndex)
            leftId = leftIdx
            rightId = rightIdx
        }

        let counter = clock.tick()
        let id = OpId(counter: counter, site: site.value)

        // Reserve counter space for all characters in the insertion
        let textLength = text.count
        if textLength > 1 {
            for _ in 1..<textLength {
                clock.tick()
            }
        }

        let item = TextItem(
            id: id,
            originLeft: leftId,
            originRight: rightId,
            content: text,
            length: textLength
        )

        integrate(item)
        updateStateVector(site: site.value, counter: id.counter + UInt64(textLength) - 1)

        let op = TextOp.insert(InsertOp(
            id: id,
            originLeft: leftId,
            originRight: rightId,
            text: text
        ))
        opLog.append(op)
        return op
    }

    /// Delete `length` characters starting at a visible position. Returns the op to broadcast.
    public mutating func delete(at visibleIndex: Int, length: Int) -> TextOp {
        guard length > 0 else {
            fatalError("Cannot delete 0 characters")
        }

        let targets = collectDeleteTargets(at: visibleIndex, length: length)

        // Apply the deletion locally
        for target in targets {
            applyDeleteTarget(target)
        }

        let counter = clock.tick()
        let op = TextOp.delete(DeleteOp(
            targets: targets,
            site: site.value,
            counter: counter
        ))
        updateStateVector(site: site.value, counter: counter)
        opLog.append(op)
        return op
    }

    // MARK: - Remote ops

    /// Apply a remote operation. Returns visible changes for the editor to apply.
    public mutating func applyRemote(_ op: TextOp) -> [VisibleChange] {
        // Check if we've already seen this operation
        if hasApplied(op) {
            return []
        }

        clock.merge(remote: op.counter)

        switch op {
        case .insert(let insertOp):
            return applyRemoteInsert(insertOp)
        case .delete(let deleteOp):
            return applyRemoteDelete(deleteOp)
        }
    }

    // MARK: - Private helpers

    private mutating func applyRemoteInsert(_ op: InsertOp) -> [VisibleChange] {
        guard !op.text.isEmpty else {
            updateStateVector(site: op.id.site, counter: op.id.counter)
            opLog.append(.insert(op))
            return []
        }
        let item = TextItem(
            id: op.id,
            originLeft: op.originLeft,
            originRight: op.originRight,
            content: op.text,
            length: op.text.count
        )

        let insertionIndex = integrate(item)
        let maxCounter = op.id.counter + UInt64(op.text.count) - 1
        updateStateVector(site: op.id.site, counter: maxCounter)
        opLog.append(.insert(op))

        // Compute the visible position of the insertion
        let visPos = visibleIndexOfItem(at: insertionIndex)
        if item.isFullyDeleted {
            return []
        }
        return [.insert(at: visPos, text: op.text)]
    }

    private mutating func applyRemoteDelete(_ op: DeleteOp) -> [VisibleChange] {
        var changes: [VisibleChange] = []

        // Process targets in reverse order so positions don't shift
        let sortedTargets = op.targets.sorted { lhs, rhs in
            let lhsPos = visibleIndexOfOpId(lhs.id)
            let rhsPos = visibleIndexOfOpId(rhs.id)
            return (lhsPos ?? Int.max) > (rhsPos ?? Int.max)
        }

        for target in sortedTargets {
            // Emit one visible delete per currently-visible character in the
            // target's ID-space range. `target.count` is an ID-space count and
            // may include characters already tombstoned on this replica, so it
            // must not be treated as a visible length. Walk the range
            // right-to-left (highest counter first) so each delete's visible
            // index stays valid as earlier deletes shift positions.
            for charOffset in stride(from: target.count - 1, through: 0, by: -1) {
                let charId = OpId(
                    counter: target.id.counter + UInt64(charOffset),
                    site: target.id.site
                )
                if let visPos = visibleIndexOfOpId(charId) {
                    changes.append(.delete(at: visPos, length: 1))
                }
                deleteCharById(charId)
            }
        }

        updateStateVector(site: op.site, counter: op.counter)
        opLog.append(.delete(op))
        return changes
    }

    private func hasApplied(_ op: TextOp) -> Bool {
        if opLog.contains(where: { existing in
            existing.site == op.site && existing.counter == op.counter
        }) {
            return true
        }

        switch op {
        case .insert(let insertOp):
            return hasAppliedInsert(insertOp)
        case .delete(let deleteOp):
            return hasAppliedDelete(deleteOp)
        }
    }

    private func hasAppliedInsert(_ op: InsertOp) -> Bool {
        let textLength = op.text.count
        guard textLength > 0 else {
            return (stateVector[op.id.site] ?? 0) >= op.id.counter
        }
        let maxCounter = op.id.counter + UInt64(textLength) - 1
        guard (stateVector[op.id.site] ?? 0) >= maxCounter else {
            return false
        }
        return containsIdRange(startingAt: op.id, count: textLength)
    }

    private func hasAppliedDelete(_ op: DeleteOp) -> Bool {
        guard (stateVector[op.site] ?? 0) >= op.counter else {
            return false
        }
        return op.targets.allSatisfy { target in
            target.count < 1 || deleteTargetAlreadyApplied(target)
        }
    }

    private func containsIdRange(startingAt start: OpId, count: Int) -> Bool {
        for offset in 0..<count {
            let id = OpId(counter: start.counter + UInt64(offset), site: start.site)
            guard items.contains(where: { $0.contains(id) }) else {
                return false
            }
        }
        return true
    }

    private func deleteTargetAlreadyApplied(_ target: DeleteTarget) -> Bool {
        for offset in 0..<target.count {
            let id = OpId(counter: target.id.counter + UInt64(offset), site: target.id.site)
            guard let item = items.first(where: { $0.contains(id) }) else {
                continue
            }
            if !item.isFullyDeleted {
                return false
            }
        }
        return true
    }

    private mutating func applyDeleteTarget(_ target: DeleteTarget) {
        for charOffset in 0..<target.count {
            let targetId = OpId(
                counter: target.id.counter + UInt64(charOffset),
                site: target.id.site
            )
            deleteCharById(targetId)
        }
    }

    private mutating func deleteCharById(_ id: OpId) {
        for i in 0..<items.count {
            if let offset = items[i].offset(of: id) {
                // Re-deletion of an already-tombstoned character is a no-op.
                // Spans are always either fully visible or fully deleted
                // (deleteCharById splits multi-char spans so only a single-char
                // tombstone is produced; mergeRight/splitItem preserve that
                // invariant), so a fully-deleted span has empty content while
                // length > 1. Falling through to splitAndDelete would slice that
                // empty content by charOffset and trap. This is reachable on the
                // remote path: applyRemoteDelete of a character a concurrent
                // site already deleted (hasAppliedDelete is false when that site
                // is unseen) after gc has compacted the run into one tombstone.
                if items[i].isFullyDeleted {
                    return
                }
                // If this is a single-char item or the whole item matches, mark it
                if items[i].length == 1 {
                    items[i].content = ""
                    items[i].deletedCount = 1
                } else {
                    // Need to split the item to delete a specific character
                    splitAndDelete(itemIndex: i, charOffset: offset)
                }
                return
            }
        }
    }

    private mutating func splitAndDelete(itemIndex: Int, charOffset: Int) {
        let item = items[itemIndex]
        let contentChars = Array(item.content)

        // Split into up to 3 parts: before, deleted char, after
        var newItems: [TextItem] = []

        if charOffset > 0 {
            let beforeContent = String(contentChars[0..<charOffset])
            newItems.append(TextItem(
                id: item.id,
                originLeft: item.originLeft,
                originRight: item.opIdAt(offset: charOffset),
                content: beforeContent,
                length: charOffset
            ))
        }

        // The deleted character
        newItems.append(TextItem(
            id: item.opIdAt(offset: charOffset),
            originLeft: charOffset > 0 ? item.opIdAt(offset: charOffset - 1) : item.originLeft,
            originRight: charOffset + 1 < item.length ? item.opIdAt(offset: charOffset + 1) : item.originRight,
            content: "",
            length: 1,
            deletedCount: 1
        ))

        if charOffset + 1 < item.length {
            let afterContent = String(contentChars[(charOffset + 1)...])
            newItems.append(TextItem(
                id: item.opIdAt(offset: charOffset + 1),
                originLeft: item.opIdAt(offset: charOffset),
                originRight: item.originRight,
                content: afterContent,
                length: item.length - charOffset - 1
            ))
        }

        items.replaceSubrange(itemIndex...itemIndex, with: newItems)
    }

    /// Collect OpId targets for deleting `length` visible characters at `visibleIndex`.
    private func collectDeleteTargets(at visibleIndex: Int, length: Int) -> [DeleteTarget] {
        var targets: [DeleteTarget] = []
        var remaining = length
        var visPos = 0

        for item in items where !item.isFullyDeleted {
            let itemVisLen = item.visibleLength
            if visPos + itemVisLen <= visibleIndex {
                visPos += itemVisLen
                continue
            }

            let startInItem = max(0, visibleIndex - visPos)
            let countInItem = min(remaining, itemVisLen - startInItem)

            if countInItem > 0 {
                let startId = item.opIdAt(offset: startInItem)
                targets.append(DeleteTarget(id: startId, count: countInItem))
                remaining -= countInItem
            }

            visPos += itemVisLen
            if remaining <= 0 { break }
        }

        return targets
    }

    private mutating func updateStateVector(site: String, counter: UInt64) {
        let current = stateVector[site] ?? 0
        if counter > current {
            stateVector[site] = counter
        }
    }

    // MARK: - Snapshot

    /// Serialize the full CRDT state for persistence.
    public func snapshot() -> Data {
        // swiftlint:disable:next force_try
        try! JSONEncoder().encode(self)
    }

    /// Restore a CRDT from a serialized snapshot.
    public static func fromSnapshot(_ data: Data) throws -> TextCRDT {
        try JSONDecoder().decode(TextCRDT.self, from: data)
    }
}
