//
//  FuzzyMatcher.swift
//  BurinApp
//
//  LSP completion sorting using fuzzy matching from BurinCore.
//  Core matching logic lives in BurinCore/Tools/FuzzyMatcher.swift.
//

import Foundation
import LSPClient
import BurinCore

/// Wrapper that pairs an LSPCompletionItem with fuzzy match data for rendering.
struct LSPCompletionItemWrapper {
    let item: LSPCompletionItem
    var matchedIndices: [Int] = []
}

/// LSP-specific fuzzy completion sorting.
enum FuzzyCompletionSorter {

    /// Sort completion items by fuzzy match quality against a typed prefix.
    /// Items that don't match at all are excluded.
    static func sortCompletions(
        items: [LSPCompletionItemWrapper],
        prefix: String,
        recentlyUsed: Set<String> = []
    ) -> [LSPCompletionItemWrapper] {
        guard !prefix.isEmpty else {
            return items.sorted { a, b in
                let aSort = a.item.sortText ?? a.item.label
                let bSort = b.item.sortText ?? b.item.label
                return aSort < bSort
            }
        }

        var scored: [(wrapper: LSPCompletionItemWrapper, result: FuzzyMatchResult)] = []

        for wrapper in items {
            if let result = FuzzyMatcher.match(pattern: prefix, text: wrapper.item.label) {
                scored.append((wrapper, result))
            }
        }

        return scored.sorted { a, b in
            let aRecent = recentlyUsed.contains(a.wrapper.item.label) ? 50 : 0
            let bRecent = recentlyUsed.contains(b.wrapper.item.label) ? 50 : 0

            let aScore = a.result.score + aRecent
            let bScore = b.result.score + bRecent

            if aScore != bScore { return aScore > bScore }

            let aSort = a.wrapper.item.sortText ?? a.wrapper.item.label
            let bSort = b.wrapper.item.sortText ?? b.wrapper.item.label
            return aSort < bSort
        }.map(\.wrapper)
    }
}
