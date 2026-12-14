//
//  SettingsSearchNavigation.swift
//  BurinApp
//
//  Pure navigation helpers for ranked Settings search results.
//

import BurinCore
import Foundation

struct SettingsSearchSelection: Equatable, Sendable {
    var query: String
    var hits: [SettingsSearchHit]
    var selectedIndex: Int
    var highlightedRowID: String?

    var selectedHit: SettingsSearchHit? {
        guard !hits.isEmpty, hits.indices.contains(selectedIndex) else { return nil }
        return hits[selectedIndex]
    }

    var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var showsEmptyState: Bool {
        isSearching && hits.isEmpty
    }
}

enum SettingsSearchNavigation {
    static func selection(
        for query: String,
        index: SettingsSearchIndex,
        previousSelectedRowID: String? = nil
    ) -> SettingsSearchSelection {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return SettingsSearchSelection(
                query: query,
                hits: [],
                selectedIndex: 0,
                highlightedRowID: nil
            )
        }

        let hits = index.search(trimmed)
        let selectedIndex: Int
        if let previousSelectedRowID,
           let prior = hits.firstIndex(where: { $0.rowID == previousSelectedRowID }) {
            selectedIndex = prior
        } else {
            selectedIndex = hits.isEmpty ? 0 : 0
        }

        return SettingsSearchSelection(
            query: query,
            hits: hits,
            selectedIndex: selectedIndex,
            highlightedRowID: hits.isEmpty ? nil : hits[selectedIndex].rowID
        )
    }

    static func moveSelection(
        _ selection: SettingsSearchSelection,
        delta: Int
    ) -> SettingsSearchSelection {
        guard !selection.hits.isEmpty else { return selection }
        let count = selection.hits.count
        let next = (selection.selectedIndex + delta + count) % count
        var updated = selection
        updated.selectedIndex = next
        updated.highlightedRowID = selection.hits[next].rowID
        return updated
    }

    static func confirmSelection(
        _ selection: SettingsSearchSelection
    ) -> SettingsSearchSelection {
        guard let hit = selection.selectedHit else { return selection }
        var updated = selection
        updated.highlightedRowID = hit.rowID
        return updated
    }

    static func announcement(for hit: SettingsSearchHit) -> String {
        "\(hit.title), \(SettingsSearchCorpus.breadcrumb(for: hit))"
    }
}
