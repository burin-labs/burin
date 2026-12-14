//
//  ToolCallExpansionStore.swift
//  burin
//
//  Per-conversation, persistent expand/peek state for transcript tool-call
//  rows. Mirrors the TUI's stateful `/expand` + `/peek` (TUI #2699): once a
//  rollup, a per-call row, or an inline diff peek is toggled, it STAYS toggled
//  as the transcript scrolls, re-renders, and new agent events arrive.
//
//  Why this exists: `AgentToolCallGroupView` / `AgentToolCallView` previously
//  held expansion in per-row `@State`. SwiftUI tears that down and rebuilds it
//  on identity churn (new tool calls land, the `LazyVStack` recycles rows), so
//  an expanded block silently collapsed mid-run. Lifting the state into a
//  `@MainActor ObservableObject` owned by the conversation keeps it stable for
//  the life of the chat — the view becomes a pure projection of this store.
//
//  This is BurinApp-local UI state keyed by ACP tool-call id. No BurinCore
//  field is introduced; `TranscriptStore` / `ToolCallEntry` are untouched.
//

import SwiftUI

/// Persistent expand / peek state for the transcript tool-call surface, keyed
/// by ACP tool-call id (and synthetic group ids). Owned per conversation so it
/// survives view re-renders and new events.
@MainActor
final class ToolCallExpansionStore: ObservableObject {
    /// Ids (group ids or per-call tool-call ids) whose details are expanded.
    @Published private(set) var expandedIds: Set<String> = []
    /// Tool-call ids with a pinned inline diff peek (parallel to `/peek`).
    @Published private(set) var peekedIds: Set<String> = []

    /// Concrete tool rows whose user-selected detail must outrank density.
    var pinnedToolCallIds: Set<String> { expandedIds.union(peekedIds) }

    /// Inline-render budget. A peeked diff larger than this hands off to the
    /// pager seam instead of rendering thousands of lines inline. Mirrors the
    /// TUI's `/peek open` spill-to-`$PAGER` behavior. Measured in changed +
    /// context diff lines.
    let inlinePeekLineBudget: Int

    /// Ids that have already had their auto-expand seed applied, so a user
    /// collapse is never re-expanded on the next render.
    private var seededIds: Set<String> = []

    init(inlinePeekLineBudget: Int = 400) {
        self.inlinePeekLineBudget = inlinePeekLineBudget
    }

    // MARK: - Expansion

    func isExpanded(_ id: String) -> Bool {
        expandedIds.contains(id)
    }

    func setExpanded(_ id: String, _ expanded: Bool) {
        if expanded {
            expandedIds.insert(id)
        } else {
            expandedIds.remove(id)
        }
    }

    func toggleExpanded(_ id: String) {
        setExpanded(id, !isExpanded(id))
    }

    /// Seed an initial expanded state without overriding a user's later choice.
    /// Used for auto-expand heuristics (failed calls, edits, background runs):
    /// the seed only applies the first time an id is seen, so a user collapse
    /// is never re-expanded on the next render.
    func seedExpandedIfUnseen(_ id: String, expanded: Bool) {
        guard !seededIds.contains(id) else { return }
        seededIds.insert(id)
        if expanded {
            setExpanded(id, true)
        }
    }

    // MARK: - Peek

    func isPeeked(_ id: String) -> Bool {
        peekedIds.contains(id)
    }

    func togglePeeked(_ id: String) {
        if peekedIds.remove(id) == nil {
            peekedIds.insert(id)
        }
    }

    /// Clear every pinned peek (mirrors the TUI's `/peek none`).
    func clearAllPeeks() {
        peekedIds.removeAll()
    }
}
