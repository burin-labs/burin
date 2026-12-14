import Foundation

// MARK: - RGA Integration Algorithm
//
// Uses the Replicated Growable Array (RGA) conflict resolution strategy.
// When multiple items share the same originLeft, they are ordered by OpId:
// higher OpId (i.e., later or higher site) goes FIRST (closer to the origin).
// This gives consistent convergence regardless of operation application order.
//
// This is the same core algorithm used by Automerge, with proven convergence.

extension TextCRDT {

    /// Integrate a new item into the sequence.
    /// Returns the index where the item was inserted.
    @discardableResult
    internal mutating func integrate(_ newItem: TextItem) -> Int {
        if items.isEmpty {
            items.append(newItem)
            return 0
        }

        // Split items at origin boundaries if the origin points to the middle of a span.
        splitAtOriginIfNeeded(newItem.originLeft, splitAfter: true)

        // Find the position of originLeft
        let leftIdx = findItemIndex(containing: newItem.originLeft)

        // Causally-orphaned op: originLeft names an item this replica has never
        // seen. With the ordered live relay an op's origins always precede it,
        // so this only fires when merging a delta from an independently-built
        // replica. The anchor is unrecoverable, so rather than silently
        // dropping the item at the document start (`scanStart == 0`), bound it
        // by originRight — insert just before originRight if present, else
        // append at the end. An append (`originRight == nil`) then lands at the
        // tail where it belongs instead of the head.
        if newItem.originLeft != nil, leftIdx == nil {
            return integrateOrphan(newItem)
        }

        let scanStart = leftIdx.map { $0 + 1 } ?? 0

        // Scan right from originLeft to find the correct insertion point.
        // Among items that share the same originLeft (siblings), order by OpId descending
        // (higher OpId goes first / closer to the parent).
        var insertionPoint = scanStart

        for i in scanStart..<items.count {
            let existing = items[i]

            // Check if the existing item is also a child of our originLeft
            let isSibling: Bool
            if newItem.originLeft == nil && existing.originLeft == nil {
                isSibling = true
            } else if let newLeft = newItem.originLeft,
                      let existLeft = existing.originLeft,
                      newLeft == existLeft {
                isSibling = true
            } else {
                isSibling = false
            }

            if isSibling {
                // Both inserted after the same character.
                // Higher OpId goes first (closer to the parent).
                if newItem.id > existing.id {
                    insertionPoint = i
                    break
                }
                // existing.id > newItem.id → existing goes first, continue scanning
                insertionPoint = i + 1
            } else {
                // Check if existing item's originLeft is a descendant of our originLeft
                // (i.e., it was inserted inside the subtree rooted at our sibling group).
                // If so, continue scanning past it.
                if isDescendant(existing.originLeft, of: newItem.originLeft, startingAt: scanStart) {
                    insertionPoint = i + 1
                } else {
                    // Existing item belongs to a different subtree — insert before it.
                    insertionPoint = i
                    break
                }
            }
        }

        items.insert(newItem, at: insertionPoint)
        return insertionPoint
    }

    /// Place an item whose `originLeft` is absent (never-seen anchor) by
    /// bounding it with `originRight`: insert directly before originRight when
    /// it is present, otherwise append at the tail. This keeps an orphaned
    /// append at the end of the document instead of the document start.
    private mutating func integrateOrphan(_ newItem: TextItem) -> Int {
        splitAtOriginIfNeeded(newItem.originRight, splitAfter: false)
        if let rightIdx = findItemIndex(containing: newItem.originRight) {
            items.insert(newItem, at: rightIdx)
            return rightIdx
        }
        items.append(newItem)
        return items.count - 1
    }

    /// Check if `opId` is a descendant of `ancestorId` in the item tree.
    /// A descendant means it was inserted after an item that was itself inserted
    /// after ancestorId (transitively).
    private func isDescendant(_ opId: OpId?, of ancestorId: OpId?,
                              startingAt scanStart: Int) -> Bool {
        guard let opId = opId else { return ancestorId == nil }
        if let ancestor = ancestorId, opId == ancestor { return true }

        // Walk the originLeft chain from opId back toward the root.
        // If we encounter ancestorId, it's a descendant.
        var current: OpId? = opId
        var depth = 0
        while let cur = current, depth < 100 {
            // Find the item containing cur
            guard let idx = findItemIndex(containing: cur), idx >= scanStart else {
                return false
            }
            let item = items[idx]
            if item.originLeft == ancestorId ||
               (item.originLeft == nil && ancestorId == nil) {
                return true
            }
            current = item.originLeft
            depth += 1
        }
        return false
    }

    /// If the given OpId is in the middle of a multi-character item, split that item.
    private mutating func splitAtOriginIfNeeded(_ opId: OpId?, splitAfter: Bool) {
        guard let opId = opId else { return }

        for i in 0..<items.count {
            guard let offset = items[i].offset(of: opId) else { continue }

            let item = items[i]
            if item.length <= 1 { return }

            if splitAfter {
                if offset == item.length - 1 { return }
                splitItem(at: i, splitPoint: offset + 1)
            } else {
                if offset == 0 { return }
                splitItem(at: i, splitPoint: offset)
            }
            return
        }
    }

    /// Split an item at the given character offset within it.
    private mutating func splitItem(at itemIndex: Int, splitPoint: Int) {
        let item = items[itemIndex]
        let leftContent: String
        let rightContent: String

        if item.isFullyDeleted {
            leftContent = ""
            rightContent = ""
        } else {
            let chars = Array(item.content)
            leftContent = String(chars[0..<splitPoint])
            rightContent = String(chars[splitPoint...])
        }

        let leftItem = TextItem(
            id: item.id,
            originLeft: item.originLeft,
            originRight: item.opIdAt(offset: splitPoint),
            content: leftContent,
            length: splitPoint,
            deletedCount: item.isFullyDeleted ? splitPoint : 0
        )
        let rightItem = TextItem(
            id: item.opIdAt(offset: splitPoint),
            originLeft: item.opIdAt(offset: splitPoint - 1),
            originRight: item.originRight,
            content: rightContent,
            length: item.length - splitPoint,
            deletedCount: item.isFullyDeleted ? (item.length - splitPoint) : 0
        )
        items.replaceSubrange(itemIndex...itemIndex, with: [leftItem, rightItem])
    }

    /// Find the index of the item that contains the given OpId.
    internal func findItemIndex(containing opId: OpId?) -> Int? {
        guard let opId = opId else { return nil }
        for i in 0..<items.count where items[i].contains(opId) {
            return i
        }
        return nil
    }
}
