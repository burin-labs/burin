//
//  BackgroundTaskStore+DayPlan.swift
//  burin
//
//  Projects active background work into the compact ledger shape used by
//  day-plan composition.
//

import BurinCore
import Foundation

extension BackgroundTaskStore {
    func dayPlanLedgerItems(roots: [String], limit: Int = 12) -> [DayPlanLedgerItem] {
        let normalizedRoots = roots.map { ($0 as NSString).standardizingPath }
        return tasks
            .filter { !$0.status.isTerminal }
            .prefix(limit)
            .map { task in
                let title = task.task.trimmingCharacters(in: .whitespacesAndNewlines)
                let summary = Self.dayPlanSummary(task.summaryText, title: title)
                return DayPlanLedgerItem(
                    id: task.id,
                    title: title.isEmpty ? task.workerName : title,
                    scope: Self.dayPlanScope(for: task, roots: normalizedRoots),
                    kind: task.workerName,
                    summary: summary
                )
            }
    }

    private static func dayPlanSummary(_ summary: String, title: String) -> String? {
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != title else { return nil }
        return dayPlanClipped(trimmed, limit: 320)
    }

    private static func dayPlanScope(for task: BackgroundTaskSnapshot, roots: [String]) -> String? {
        let candidatePaths = task.artifacts.flatMap(\.filePaths)
            + [task.childRunPath, task.snapshotPath].compactMap { $0 }
        for path in candidatePaths {
            let normalized = (path as NSString).standardizingPath
            if let root = roots.first(where: { dayPlanPath(normalized, isUnder: $0) }) {
                return URL(fileURLWithPath: root, isDirectory: true).lastPathComponent
            }
        }
        return task.parentStageID
    }

    private static func dayPlanPath(_ path: String, isUnder root: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    private static func dayPlanClipped(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines) + "..."
    }
}
