//
//  SteeringModePresentation.swift
//  burin
//

import BurinCore
import Foundation

/// The one place `ReminderDeliveryMode` — a Harn-owned wire value — becomes
/// words a user reads.
///
/// The raw cases (`interrupt_immediate`, `finish_step`, `audit_only`) are
/// Harn-owned names. In Quick Steer, the first two send user messages through
/// prompt delivery; `audit_only` saves a session note the agent will not see.
/// Every surface goes through this type instead of rendering `rawValue` or
/// carrying its own switch. Adding a mode to the protocol therefore fails to
/// compile in exactly one place.
struct SteeringModePresentation: Equatable {
    /// Segment label: the answer to "when does the agent see this".
    let label: String
    /// One line saying what the agent will actually do with the message.
    let detail: String
    /// Confirm-button title. Never-delivered notes are saved, not sent.
    let submitTitle: String
    init(_ mode: ReminderDeliveryMode) {
        switch mode {
        case .interruptImmediate:
            label = L10n.Steering.deliverNow
            detail = L10n.Steering.deliverNowDetail
            submitTitle = L10n.Steering.send
        case .finishStep:
            label = L10n.Steering.deliverAfterStep
            detail = L10n.Steering.deliverAfterStepDetail
            submitTitle = L10n.Steering.send
        case .auditOnly:
            label = L10n.Steering.deliverNever
            detail = L10n.Steering.deliverNeverDetail
            submitTitle = L10n.Steering.saveNote
        }
    }
}

extension ReminderDeliveryMode {
    var presentation: SteeringModePresentation { SteeringModePresentation(self) }
}
