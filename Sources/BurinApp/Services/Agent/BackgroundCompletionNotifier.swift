//
//  BackgroundCompletionNotifier.swift
//  BurinApp
//
//  Surfaces a system notification when a long-running agent session
//  finishes while the IDE is in the background or while it was closed.
//
//  Driven by `HarnSessionRegistry` state transitions: any entry that
//  moves from `running`/`paused`/`starting` to a terminal state
//  (`finished`/`failed`) gets a notification provided the IDE is not the
//  foreground app at that moment OR a re-attach on IDE launch finds the
//  entry in a terminal state without a prior delivery.
//
//  De-duplicated by session UUID across the IDE's lifetime via
//  UserDefaults so a session is never announced twice.
//

import AppKit
import Combine
import Foundation
import BurinCore

@MainActor
final class BackgroundCompletionNotifier {
    static let shared = BackgroundCompletionNotifier()

    private static let deliveredKey = "burin_backgroundCompletionDeliveredIDs"
    /// Hard cap on the delivered-ID list so a long-lived workspace
    /// doesn't grow `UserDefaults` unboundedly. We only need enough
    /// history to dedupe across IDE launches, not forever.
    private static let deliveredIDsCap = 256

    private var cancellables: Set<AnyCancellable> = []
    private var lastSeenStates: [UUID: HarnSessionState] = [:]

    private init() {}

    func install() {
        guard cancellables.isEmpty else { return }

        // Seed lastSeenStates from anything already in the registry — eg.
        // rehydrated from the persistent cache — so we don't fire stale
        // completion notifications for things that already finished hours
        // ago in a previous IDE launch.
        for entry in HarnSessionRegistry.shared.entries {
            lastSeenStates[entry.id] = entry.state
        }

        HarnSessionRegistry.shared.$entries
            .sink { [weak self] entries in
                self?.handleEntries(entries)
            }
            .store(in: &cancellables)
    }

    private func handleEntries(_ entries: [HarnSessionEntry]) {
        // FIFO-order delivered-id history. New IDs append; the head is
        // dropped once we exceed the cap.
        var deliveredIDs = UserDefaults.standard.stringArray(forKey: Self.deliveredKey) ?? []
        let deliveredSet = Set(deliveredIDs)
        var newlyDelivered: [String] = []

        for entry in entries {
            let previous = lastSeenStates[entry.id]
            lastSeenStates[entry.id] = entry.state

            let isTerminalNow = entry.state == .finished || entry.state == .failed
            guard isTerminalNow else { continue }

            let alreadyDelivered = deliveredSet.contains(entry.id.uuidString)
            let transitionedNow = previous != nil && previous != .finished && previous != .failed

            // First sighting that was already terminal still fires —
            // covers the case where the IDE was closed when the session
            // completed and the persistent cache replayed it on launch.
            guard !alreadyDelivered, transitionedNow || previous == nil else { continue }

            newlyDelivered.append(entry.id.uuidString)
            deliver(for: entry)
        }

        guard !newlyDelivered.isEmpty else { return }
        deliveredIDs.append(contentsOf: newlyDelivered)
        if deliveredIDs.count > Self.deliveredIDsCap {
            deliveredIDs.removeFirst(deliveredIDs.count - Self.deliveredIDsCap)
        }
        UserDefaults.standard.set(deliveredIDs, forKey: Self.deliveredKey)
    }

    func deliver(for entry: HarnSessionEntry, through notifications: NotificationManager = .shared) {
        // Route through the shared notification manager so the decision honors
        // the machine-global `notifications` config (master enabled, per-event
        // flag, channel, and real focus-gating). The manager's deliverer
        // applies the app-bundle guard and permission request.
        let outcome: NotificationManager.AgentRunOutcome = entry.state == .failed ? .failed : .completed
        let title = entry.state == .finished ? "Burin agent finished" : "Burin agent failed"
        notifications.notifyAgentOutcome(
            outcome: outcome,
            isActive: NSApplication.shared.isActive,
            title: title,
            body: entry.label.isEmpty ? entry.projectRoot : entry.label,
            detail: Self.lastAssistantMessage(in: entry),
            elapsedSeconds: Self.turnDurationSeconds(for: entry),
            sessionRoute: SessionTitleService.SessionRoute(entry),
            userInfo: [
                "workflow_notification_id": entry.id.uuidString,
                "session_id": entry.id.uuidString,
                "project_root": entry.projectRoot
            ]
        )
    }

    /// The turn's wall-clock duration in whole seconds, from the session's
    /// `startedAt`/`endedAt` stamps, for the `minTurnSeconds` floor. Returns
    /// `nil` when `endedAt` was never stamped so the caller treats the duration
    /// as unknown and does not suppress on missing data. Floors to whole seconds
    /// to match the TUI's integer `passes_min_turn` comparison; a negative delta
    /// (clock skew) floors to 0.
    private static func turnDurationSeconds(for entry: HarnSessionEntry) -> Int? {
        guard let endedAt = entry.endedAt else { return nil }
        let interval = endedAt.timeIntervalSince(entry.startedAt)
        return interval > 0 ? Int(interval) : 0
    }

    /// Cap on the assistant prose we feed the optional summary prompt, matching
    /// the TUI's ~600-char last-assistant context so a long final message can't
    /// bloat the request.
    private static let summaryContextCap = 600

    /// The final assistant message in the session's live transcript snapshot, if
    /// any, used only to enrich the optional LLM summary. Returns `nil` when the
    /// source never streamed assistant prose (e.g. a headless run) — delivery
    /// then falls back to summarizing on event + title.
    private static func lastAssistantMessage(in entry: HarnSessionEntry) -> String? {
        let text = entry.transcriptSnapshot
            .last { ($0["role"] ?? "").lowercased() == "assistant" }?["content"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let text, !text.isEmpty else { return nil }
        return String(text.prefix(summaryContextCap))
    }
}
