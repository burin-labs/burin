//
//  TranscriptActivitySummary.swift
//  BurinCore
//
//  The one-line label of a folded activity row: what a run of exploration and
//  routine-work calls did, counted by kind ("Read 3 files, ran 4 commands").
//

import Foundation

public enum TranscriptActivitySummary {
    /// What one call contributes to the label.
    enum Activity: CaseIterable {
        case read, search, command, plan, web, other

        func phrase(_ count: Int) -> String {
            switch self {
            case .read: return count == 1 ? "read 1 file" : "read \(count) files"
            case .search: return count == 1 ? "searched once" : "searched \(count) times"
            case .command: return count == 1 ? "ran 1 command" : "ran \(count) commands"
            case .plan: return "made a plan"
            case .web: return count == 1 ? "checked 1 web page" : "checked \(count) web pages"
            case .other: return count == 1 ? "1 other step" : "\(count) other steps"
            }
        }
    }

    /// Nil when the run is a single call or one kind of activity; the caller
    /// keeps its own label for those.
    public static func label(for entries: [ToolCallEntry]) -> String? {
        var counts: [Activity: Int] = [:]
        for entry in entries {
            guard let activity = activity(for: entry) else { continue }
            counts[activity, default: 0] += 1
        }
        guard entries.count > 1, counts.count > 1 else { return nil }
        let phrase = Activity.allCases
            .compactMap { activity in counts[activity].map { activity.phrase($0) } }
            .joined(separator: ", ")
        return phrase.prefix(1).uppercased() + phrase.dropFirst()
    }

    /// Progress reports say nothing the transcript does not; they are not counted.
    static func activity(for entry: ToolCallEntry) -> Activity? {
        let name = ToolPresentation.canonicalName(entry.name.lowercased())
        switch name {
        case "agent_progress": return nil
        case "emit_plan": return .plan
        case "web_search", "web_fetch": return .web
        default: break
        }
        switch entry.kind ?? ToolPresentationRegistry.kind(forName: name) {
        case .read: return .read
        case .search: return name == "look" ? .read : .search
        case .execute: return .command
        case .fetch: return .web
        case .edit, .delete, .move, .think, .other: return .other
        }
    }
}
