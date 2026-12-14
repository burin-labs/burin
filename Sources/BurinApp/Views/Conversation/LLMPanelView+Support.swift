// LLMPanelView+Support.swift
// Shared string helpers.

import SwiftUI
import BurinCore
import os

extension String {
    var firstLineForTaskRequest: String {
        components(separatedBy: .newlines)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    var lastPathComponentForTaskRequest: String? {
        URL(fileURLWithPath: self).lastPathComponent.trimmedNonEmpty
    }

    func truncatedTaskRequestText(limit: Int) -> String {
        guard count > limit else { return self }
        return String(prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension Array where Element == String {
    var deduplicatedTaskRequestValues: [String] {
        var seen: Set<String> = []
        return filter { seen.insert($0).inserted }
    }
}
