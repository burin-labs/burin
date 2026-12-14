//
//  HeartbeatViewState.swift
//  burin
//

import BurinCore
import Foundation
import SwiftUI

/// Long-running-session heartbeat / liveness view-state (IDE parity for the
/// Rust TUI heartbeat chip, mirrors TUI #2697 / epic #1284 domain 8).
///
/// The agent processing indicator already shows a binary spinner: it spins
/// identically whether the agent is making steady progress or wedged on a stuck
/// tool call. The missing signal is *how long since something actually
/// happened*. This computes the age since the last observable agent activity
/// (`AgentProgress.lastActivityAt`, stamped in `BurinCore` whenever any agent
/// event/progress arrives) and maps it onto three lanes that mirror the TUI's
/// thresholds, so a silently-working long run is visibly distinguished from a
/// hung one at the point of supervision.
///
/// Pure value-state: every input is passed in (the progress and a `now`
/// instant), no `@State`, no I/O — directly unit-testable.
enum HeartbeatViewState {
    /// Quiet age past which the heartbeat flips from a calm pulse to a "going
    /// quiet" caution lane. Below this, a brief lull between tool calls /
    /// streamed chunks is normal and should not raise an alarm. Mirrors the
    /// TUI's `QUIET_WARN_SECS`.
    static let quietWarnSeconds: TimeInterval = 20
    /// Quiet age past which the heartbeat escalates to a "looks stalled" danger
    /// lane — long enough that a healthy run would almost always have emitted
    /// *something*. Mirrors the TUI's `QUIET_STALL_SECS`.
    static let quietStallSeconds: TimeInterval = 90
    /// Minimum gap between the turn's elapsed time and the quiet age for the two
    /// to count as *distinct* counters. Below this the quiet age still spans
    /// essentially the whole turn (nothing has landed yet), so surfacing it
    /// would restate the processing row rather than add information. Mirrors the
    /// TUI's `DEDUPE_ACTIVITY_GAP`.
    static let activityDedupeGap: TimeInterval = 2

    /// The visual lane the heartbeat occupies. There is deliberately no calm
    /// lane: while the run is active the processing row beside this chip already
    /// says so, and a second word for the same state reads as a placeholder.
    enum Lane: Equatable {
        /// Quiet past `quietWarnSeconds` — surfaces the quiet age, warning tint.
        case quietWarning
        /// Quiet past `quietStallSeconds` — surfaces the quiet age, bold danger.
        case quietDanger
    }

    /// Resolved chip content for a given progress snapshot and clock instant.
    struct Chip: Equatable {
        let lane: Lane
        /// The label rendered next to the pulse (e.g. "nothing new for 24s").
        let label: String
        /// Quiet age in whole seconds, for accessibility/tests.
        let quietSeconds: Int
    }

    /// Build the chip for an active run, or `nil` when the chip has nothing to
    /// add.
    ///
    /// The chip only ever carries the *one* signal the processing row cannot:
    /// how long it has been since anything observable happened. It is therefore
    /// absent in three cases, matching `heartbeat_hud_spans` in
    /// `crates/burin-tui/render/src/heartbeat.rs`:
    ///
    /// - no run in flight (`progress` is `nil`) — the IDE clears `agentProgress`
    ///   at idle/turn-end;
    /// - the run is recently active — the processing row already says the agent
    ///   is working, so a calm chip beside it would only restate it;
    /// - nothing has landed *yet*, so the quiet age still spans essentially the
    ///   whole turn and merely duplicates the turn timer. The stall escalation
    ///   below still fires, so a run wedged from its first tool call is never
    ///   silently hidden.
    ///
    /// A missing/zero age reads as freshly active (never a false stall).
    static func chip(for progress: AgentProgress?, now: Date = Date()) -> Chip? {
        guard let progress else { return nil }

        // Clamp to zero: a future/forward `lastActivityAt` (clock skew) reads as
        // freshly active rather than producing a negative age.
        let quiet = max(0, now.timeIntervalSince(progress.lastActivityAt))
        guard quiet >= quietWarnSeconds else { return nil }

        let elapsed = max(0, now.timeIntervalSince(progress.startTime))
        let wasActiveBeforeGoingQuiet = elapsed - quiet >= activityDedupeGap
        guard wasActiveBeforeGoingQuiet || quiet >= quietStallSeconds else { return nil }

        return Chip(
            lane: quiet >= quietStallSeconds ? .quietDanger : .quietWarning,
            label: L10n.AgentMode.heartbeatQuiet(formatQuiet(quiet)),
            quietSeconds: Int(quiet)
        )
    }

    /// Format a quiet age compactly: `24s` under a minute, `2:10` at or above
    /// one. Mirrors the TUI's `format_quiet`.
    static func formatQuiet(_ age: TimeInterval) -> String {
        let total = Int(age)
        if total < 60 {
            return "\(total)s"
        }
        let minutes = total / 60
        let seconds = total % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

extension HeartbeatViewState.Lane {
    /// Foreground tint for the lane: an orange caution while going quiet, a bold
    /// red once it looks stalled — consistent with the existing agent processing
    /// block (`.secondary` / `.red`).
    var foregroundColor: Color {
        switch self {
        case .quietWarning: return .orange
        case .quietDanger: return .red
        }
    }

    /// Whether the lane is emphasized (bold) — only the stalled danger lane is,
    /// so a stuck run is unmistakable.
    var isBold: Bool { self == .quietDanger }
}
