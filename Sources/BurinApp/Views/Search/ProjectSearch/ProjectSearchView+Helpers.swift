//
//  ProjectSearchView+Helpers.swift
//  burin
//

import SwiftUI

// MARK: - ProjectSearchView Computed Properties

extension ProjectSearchView {

    var filtersActive: Bool {
        !searchModel.includePattern.trimmingCharacters(in: .whitespaces).isEmpty
            || !searchModel.excludePattern.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var filterLabel: String {
        if let filterId = searchModel.selectedLanguageFilter,
           let filter = searchModel.languageFilters.first(where: { $0.id == filterId }) {
            return filter.displayName
        }
        return "All"
    }

    var filterIcon: String {
        if let filterId = searchModel.selectedLanguageFilter,
           let filter = searchModel.languageFilters.first(where: { $0.id == filterId }) {
            return filter.icon
        }
        return "doc"
    }

    var resultSummary: String {
        let total = searchModel.resultCount
        let files = searchModel.fileCount
        if searchModel.isTruncated { return "First \(total) matches. Narrow your search to replace all." }
        if total == 0 { return "" }
        return "\(total) result\(total == 1 ? "" : "s") in \(files) file\(files == 1 ? "" : "s")"
    }

    /// Grouped results from the model (cached, only recomputed when results change)
    var groupedResults: [String: [SearchResult]] {
        searchModel.groupedResults
    }
}
