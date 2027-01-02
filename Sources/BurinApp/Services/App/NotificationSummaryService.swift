//
//  NotificationSummaryService.swift
//  burin
//
//  Resolves the optional one-line, LLM-summarized notification headline (PR3)
//  for the IDE. Thin adapter over the shared `oneshot/notification-summary`
//  Harn pipeline — the SAME summary source the TUI uses, so routing and prompt
//  wording live in one place (Harn), not per-host.
//
//  Graceful degradation is mandatory: any failure (no project root, pipeline
//  error, `ok:false`, empty headline, or a decode failure) returns `nil`, and
//  the caller posts the plain PR2 notification body. Never throws.
//

import Foundation
import BurinCore

/// A resolved notification headline plus its coarse urgency (`normal` |
/// `attention`), the two fields the summary pipeline returns that the host
/// delivery layer consumes: `headline` replaces the plain toast body and
/// `urgency` picks the sound / interruption level.
struct NotificationSummaryOutcome: Sendable, Equatable {
    let headline: String
    let urgency: String
}

enum NotificationSummaryService {
    /// The pipeline's JSON result shape (`{ ok, headline, urgency }`). Decoded at
    /// the boundary instead of poking at untyped JSON.
    private struct SummaryResult: Decodable {
        let ok: Bool
        let headline: String?
        let urgency: String?
    }

    /// Cap the context we feed the summary prompt so a long turn can't bloat the
    /// request.
    private static let maxDetailCharacters = 600

    /// Resolve a one-line headline plus urgency for a turn-lifecycle
    /// notification, or `nil` when a summary could not be produced (the caller
    /// then uses the plain body at `normal` urgency).
    ///
    /// `detail` is the enriched context threaded from the trigger site — the
    /// pending question / approval summary for needs-input, or the last
    /// assistant message for a completed/failed turn. It is mapped to the
    /// pipeline's `pending_question` / `last_message` key by event and capped so
    /// a long turn can't bloat the request.
    static func summarize(
        event: NotificationEvent,
        projectRoot: String,
        sessionTitle: String,
        detail: String,
        model: String,
        sessionRoute: SessionTitleService.SessionRoute?,
        timeout: TimeInterval = 20
    ) async -> NotificationSummaryOutcome? {
        guard !projectRoot.isEmpty, await HarnPipelineInvocation.mayStartBesideTurn(in: projectRoot) else { return nil }

        var input: [String: HarnValue] = [
            "event": .string(eventKey(event)),
            "project": .string((projectRoot as NSString).lastPathComponent),
            "session_title": .string(sessionTitle),
            "model": .string(model)
        ]
        let trimmedDetail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDetail.isEmpty {
            let key = event == .needsInput ? "pending_question" : "last_message"
            input[key] = .string(String(trimmedDetail.prefix(maxDetailCharacters)))
        }
        sessionRoute?.add(to: &input)

        let result = await HarnPipelineInvocation.runJSONData(
            pipeline: "oneshot/notification-summary",
            projectRoot: projectRoot,
            input: input,
            timeout: timeout
        )
        switch result {
        case .success(let data):
            guard let decoded = try? JSONDecoder().decode(SummaryResult.self, from: data),
                  decoded.ok,
                  let headline = decoded.headline?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !headline.isEmpty else {
                return nil
            }
            // The pipeline constrains urgency to `normal | attention`; anything
            // else (or absent) degrades to `normal`.
            let urgency = decoded.urgency == "attention" ? "attention" : "normal"
            return NotificationSummaryOutcome(headline: headline, urgency: urgency)
        case .failure:
            return nil
        }
    }

    /// Cross-host contract: these strings MUST match the TUI's
    /// `notify::summary_event_key` and the `event` values consumed by
    /// `oneshot/notification-summary.harn`. Kept in lockstep so the summary
    /// pipeline routes identically from either host; each surface pins the
    /// literals in its own test.
    private static func eventKey(_ event: NotificationEvent) -> String {
        switch event {
        case .turnComplete: return "turn_complete"
        case .needsInput: return "needs_input"
        case .failed: return "failed"
        }
    }
}
