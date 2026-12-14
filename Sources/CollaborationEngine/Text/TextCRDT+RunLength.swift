import Foundation

// MARK: - Run-length encoding: merge adjacent items to reduce item count

extension TextCRDT {

    /// Attempt to merge the item at the given index with its neighbors.
    internal mutating func compactItems(around index: Int) {
        guard index < items.count else { return }

        // Try merging with the right neighbor
        if index + 1 < items.count && canMerge(items[index], items[index + 1]) {
            mergeRight(at: index)
        }

        // Try merging with the left neighbor
        if index > 0 && canMerge(items[index - 1], items[index]) {
            mergeRight(at: index - 1)
        }
    }

    /// Compact all adjacent mergeable items in the document.
    internal mutating func compactAllItems() {
        var i = 0
        while i + 1 < items.count {
            if canMerge(items[i], items[i + 1]) {
                mergeRight(at: i)
                // Don't advance — check if the merged item can merge with the next
            } else {
                i += 1
            }
        }
    }

    /// Check if two adjacent items can be merged into one.
    private func canMerge(_ left: TextItem, _ right: TextItem) -> Bool {
        // Must be from the same site
        guard left.id.site == right.id.site else { return false }

        // Must have consecutive counters
        guard left.id.counter + UInt64(left.length) == right.id.counter else { return false }

        // Must have the same deletion state
        guard left.isFullyDeleted == right.isFullyDeleted else { return false }

        // The right item's originLeft must point to the left item's last character
        guard right.originLeft == left.opIdAt(offset: left.length - 1) else { return false }

        return true
    }

    /// Merge the item at index with the item at index+1.
    private mutating func mergeRight(at index: Int) {
        let left = items[index]
        let right = items[index + 1]

        let merged = TextItem(
            id: left.id,
            originLeft: left.originLeft,
            originRight: right.originRight,
            content: left.content + right.content,
            length: left.length + right.length,
            deletedCount: left.deletedCount + right.deletedCount
        )

        items.replaceSubrange(index...(index + 1), with: [merged])
    }
}
