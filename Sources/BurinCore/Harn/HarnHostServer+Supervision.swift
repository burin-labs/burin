//
//  HarnHostServer+Supervision.swift
//  BurinCore
//
//  Supervision-event surface for the Burin transcript. Policy-hook decisions and
//  ACP `session/request_permission` outcomes (deny / approve /
//  rewrite / escalate / flag) get a first-class transcript row so the
//  user sees *why* a tool call was approved or blocked instead of an
//  opaque command failure.
//
//  This file owns the small `appendSupervisionEvent` helper plus the
//  envelope-decoder for upcoming Harn `session/policy_decision` events
//  (parked behind a feature-detect on the update type so older harn
//  binaries that don't emit the variant continue to work unchanged).
//

import Foundation

extension HarnHostServer {
    /// Push a supervision event into the active `TranscriptStore` so
    /// the IDE, host, and TUI surfaces all render it the same way.
    /// Caller-supplied — used by `HarnHostServer+Permissions`,
    /// `process.cancel`, and the policy-hook adapter once Harn ships
    /// `session/policy_decision`.
    ///
    /// `toolCallId` is optional: pre-spawn deny decisions don't have a
    /// matching tool-call row yet, but completion-side cancel and
    /// post-hook events should pass the originating ID so renderers can
    /// co-locate the supervision row beside its triggering call.
    func appendSupervisionEvent(
        kind: SupervisionEventEntry.Kind,
        toolName: String,
        toolCallId: String? = nil,
        reason: String,
        labels: [String] = []
    ) {
        guard let store = transcriptStore else { return }
        let event = SupervisionEventEntry(
            kind: kind,
            toolName: toolName,
            toolCallId: toolCallId,
            reason: reason,
            labels: labels
        )
        store.apply(.appendSupervisionEvent(event))
    }
}
