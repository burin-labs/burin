import Foundation

// MARK: - Position mapping between visible indices and internal CRDT state

extension TextCRDT {

    /// Get the OpId of the character just before a visible index, and the OpId just after.
    /// Used to capture originLeft/originRight for a new insertion.
    ///
    /// Only returns OpIds of non-deleted characters. Items that are fully deleted
    /// are skipped entirely — they cannot serve as valid insertion origins because
    /// the RGA algorithm places new items relative to visible content.
    internal func visibleBoundary(at visibleIndex: Int) -> (left: OpId?, right: OpId?) {
        var visPos = 0
        var lastVisibleId: OpId?

        for item in items {
            if item.isFullyDeleted { continue }

            let itemVisLen = item.visibleLength
            if visPos + itemVisLen <= visibleIndex {
                visPos += itemVisLen
                // Use the last character's ID (safe: non-deleted items have length == visibleLength)
                lastVisibleId = item.opIdAt(offset: item.length - 1)
                continue
            }

            // The target visible index is within this item
            let offsetInItem = visibleIndex - visPos
            if offsetInItem == 0 {
                return (left: lastVisibleId, right: item.opIdAt(offset: 0))
            }

            let leftId = item.opIdAt(offset: offsetInItem - 1)
            let rightId = item.opIdAt(offset: offsetInItem)
            return (left: leftId, right: rightId)
        }

        return (left: lastVisibleId, right: nil)
    }

    /// Get the OpId of the first visible character in the document.
    internal func firstVisibleOpId() -> OpId? {
        for item in items where !item.isFullyDeleted {
            return item.opIdAt(offset: 0)
        }
        return nil
    }

    /// Get the OpId of the last visible character in the document.
    internal func lastVisibleOpId() -> OpId? {
        for item in items.reversed() where !item.isFullyDeleted {
            return item.opIdAt(offset: item.length - 1)
        }
        return nil
    }

    /// Compute the visible character index of an item at the given internal array index.
    internal func visibleIndexOfItem(at itemIndex: Int) -> Int {
        var visPos = 0
        for i in 0..<itemIndex {
            visPos += items[i].visibleLength
        }
        return visPos
    }

    /// Find the visible index of a specific OpId, or nil if the character is deleted.
    internal func visibleIndexOfOpId(_ opId: OpId) -> Int? {
        var visPos = 0
        for item in items {
            if let offset = item.offset(of: opId) {
                if item.isFullyDeleted { return nil }
                return visPos + offset
            }
            visPos += item.visibleLength
        }
        return nil
    }
}
