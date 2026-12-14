//
//  TranscriptDensityProjection.swift
//  BurinCore
//
//  The one owner of when adjacent IDE transcript rows fold together. A port of
//  `burin_tui_state::transcript_projection`, rule for rule; the design document
//  specifies the rule once and this file does not invent a second one.
//
//  Pure. No SwiftUI, no store, no I/O. The view hands in its merged timeline in
//  display order and gets back blocks; it decides how a block looks, never what
//  a block is.
//

import Foundation

/// What makes two adjacent tool calls the same group.
///
/// `.solitary` carries the row's own identity, so two solitary rows are never
/// equal and the grouping loop needs no special case for a row that cannot be
/// grouped.
public enum TranscriptToolGroupKey: Equatable, Sendable {
    /// One canonical tool name. `Read ×7`.
    case name(String)
    /// The activity family: exploration plus routine work, which folds across
    /// differing names into a single row.
    case exploration
    /// This row stands alone and never joins a neighbour.
    case solitary(String)
}

public enum TranscriptDensityProjection {
    /// One position in the merged timeline. Anything that is not a tool call
    /// ends a run: interleaved prose, a handoff, a supervision event. A hidden
    /// notice must not appear here at all; the caller filters by density first,
    /// so a row the reader cannot see never changes how the rows they can see
    /// are arranged.
    public enum Slot<Other> {
        case toolCall(ToolCallEntry)
        case other(Other)
    }

    /// One renderable unit. A run of one is still a `toolGroup`; the renderer
    /// draws that block as an individual call rather than a rollup.
    public enum Block<Other> {
        case toolGroup(key: TranscriptToolGroupKey, entries: [ToolCallEntry])
        case other(Other)
    }

    /// True when a tool call may join a group at `density`.
    ///
    /// A failed or parse-aborted row, or a command that ended abnormally
    /// (non-zero exit, timeout, kill, block), keeps its own row so a failure is
    /// never summed away into a count. An agent-lifecycle row (delegation, handoff)
    /// is a heading over other work, not a member of it.
    public static func isGroupable(
        _ entry: ToolCallEntry,
        density: TranscriptDensity,
        pinnedToolCallIDs: Set<String> = []
    ) -> Bool {
        if pinnedToolCallIDs.contains(entry.id) {
            return false
        }
        if entry.lifecycle == .failed || entry.lifecycle == .parseAborted {
            return false
        }
        // A command that exited non-zero, timed out, was killed or blocked is
        // still a `.completed` tool call; the failure lives in its command
        // summary, and a fold must never hide it.
        if entry.command?.reportsAbnormalOutcome == true {
            return false
        }
        if EventPresenter.family(for: entry) == .agentLifecycle {
            return false
        }
        return !density.forcesToolDetail
    }

    /// The group key for one tool call. Density enters the grouping rule here
    /// and nowhere else.
    public static func groupKey(
        _ entry: ToolCallEntry,
        density: TranscriptDensity,
        pinnedToolCallIDs: Set<String> = []
    ) -> TranscriptToolGroupKey {
        guard isGroupable(entry, density: density, pinnedToolCallIDs: pinnedToolCallIDs) else {
            return .solitary(entry.id)
        }
        switch density {
        // Every call is worth its own row when the reader is auditing.
        // `forcesToolDetail` has already made this unreachable; the arm is
        // written out so the intent survives a change to that rule.
        case .full:
            return .solitary(entry.id)
        // Group by what the tool *is*, so a burst of edits reads `Edit ×3`.
        case .minimal:
            return .name(entry.name.lowercased())
        // Exploration and routine work (commands, checks, plans) fold into one
        // activity row across differing names; an edit keeps its own row so
        // the reader can review and undo it.
        case .standard:
            return TranscriptExplorationTools.isExplorationTool(entry.name)
                || TranscriptRoutineTools.isRoutineTool(entry.name)
                ? .exploration
                : .solitary(entry.id)
        }
    }

    /// Fold consecutive tool calls sharing a group key; pass everything else
    /// through in place.
    public static func project<Other>(
        _ slots: [Slot<Other>],
        density: TranscriptDensity,
        pinnedToolCallIDs: Set<String> = []
    ) -> [Block<Other>] {
        var blocks: [Block<Other>] = []
        var index = 0
        while index < slots.count {
            switch slots[index] {
            case .other(let other):
                blocks.append(.other(other))
                index += 1
            case .toolCall(let first):
                let key = groupKey(first, density: density, pinnedToolCallIDs: pinnedToolCallIDs)
                var entries = [first]
                var lookAhead = index + 1
                while lookAhead < slots.count,
                      case .toolCall(let next) = slots[lookAhead],
                      groupKey(next, density: density, pinnedToolCallIDs: pinnedToolCallIDs) == key {
                    entries.append(next)
                    lookAhead += 1
                }
                blocks.append(.toolGroup(key: key, entries: entries))
                index = lookAhead
            }
        }
        return blocks
    }
}
