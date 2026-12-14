//
//  CodeReviewModels.swift
//  burin
//
//  Data models for agent-powered branch code review.
//

import Foundation
import SwiftUI

/// Model-reasoning accent shared across code review UI. Computed so a theme
/// pack switch recolors every review surface without an app restart.
var reviewAccent: Color { BurinColors.reasoning }

// MARK: - Review severity

enum ReviewSeverity: String, Codable, CaseIterable {
    case critical
    case suggestion
    case nitpick

    var label: String {
        switch self {
        case .critical: return String(localized: "Critical")
        case .suggestion: return String(localized: "Suggestion")
        case .nitpick: return String(localized: "Nitpick")
        }
    }
}

// MARK: - Review suggestion

struct ReviewSuggestion: Identifiable, Codable {
    let id: UUID
    let filePath: String
    let lineRange: [Int]?
    let severity: ReviewSeverity
    let title: String
    let description: String
    let suggestedChange: String?
    var isDismissed: Bool = false

    init(id: UUID = UUID(), filePath: String, lineRange: [Int]?, severity: ReviewSeverity, title: String, description: String, suggestedChange: String?, isDismissed: Bool = false) {
        self.id = id
        self.filePath = filePath
        self.lineRange = lineRange
        self.severity = severity
        self.title = title
        self.description = description
        self.suggestedChange = suggestedChange
        self.isDismissed = isDismissed
    }
}

// MARK: - Code review result

struct CodeReviewResult: Identifiable {
    let id = UUID()
    let branch: String
    let baseBranch: String
    var suggestions: [ReviewSuggestion]
    let summary: String
    let timestamp: Date

    var activeSuggestions: [ReviewSuggestion] {
        suggestions.filter { !$0.isDismissed }
    }

    var dismissedCount: Int {
        suggestions.filter(\.isDismissed).count
    }

    var criticalCount: Int {
        activeSuggestions.filter { $0.severity == .critical }.count
    }

    var suggestionCount: Int {
        activeSuggestions.filter { $0.severity == .suggestion }.count
    }

    var nitpickCount: Int {
        activeSuggestions.filter { $0.severity == .nitpick }.count
    }

    /// Group suggestions by file path, excluding fully-dismissed files
    var groupedByFile: [(filePath: String, suggestions: [ReviewSuggestion])] {
        let grouped = Dictionary(grouping: suggestions, by: \.filePath)
        return grouped.keys.sorted().compactMap { key in
            guard let fileSuggestions = grouped[key] else { return nil }
            guard fileSuggestions.contains(where: { !$0.isDismissed }) else { return nil }
            return (filePath: key, suggestions: fileSuggestions)
        }
    }
}
