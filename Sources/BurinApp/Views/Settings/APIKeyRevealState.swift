//
//  APIKeyRevealState.swift
//  BurinApp
//
//  The reveal ("eye") control on an API-key field.
//

import Foundation

/// Whether the reveal control on an API-key row can do anything, and what it
/// should look like.
///
/// The control used to toggle unconditionally. On a row with no key that made
/// it claim a state it was not in: the field showed nothing either way, so the
/// only feedback was an icon flipping to "hidden" over an empty field, which
/// read as a broken toggle. Revealing is meaningful only when there is text to
/// reveal, so an empty row renders the control disabled and pinned to "hidden"
/// instead of pretending.
enum APIKeyRevealState {
    /// Whether revealing would show the user anything.
    static func canReveal(input: String) -> Bool {
        !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The revealed state to actually render. An empty field is never revealed,
    /// whatever the stored toggle says, so clearing a revealed field cannot
    /// strand the icon in the crossed-out state.
    static func isRevealed(toggle: Bool, input: String) -> Bool {
        canReveal(input: input) && toggle
    }

    /// SF Symbol for the control. `eye.slash` means "currently visible, click
    /// to hide", matching the rest of the pane.
    static func iconName(toggle: Bool, input: String) -> String {
        isRevealed(toggle: toggle, input: input) ? "eye.slash" : "eye"
    }

    static func accessibilityLabel(toggle: Bool, input: String) -> String {
        guard canReveal(input: input) else {
            return SettingsL10n.APIKeys.revealUnavailable
        }
        return isRevealed(toggle: toggle, input: input)
            ? SettingsL10n.APIKeys.hideAPIKey
            : SettingsL10n.APIKeys.showAPIKey
    }

    static func accessibilityHint(input: String) -> String {
        canReveal(input: input)
            ? SettingsL10n.APIKeys.toggleAPIKeyVisibility
            : SettingsL10n.APIKeys.revealUnavailableHint
    }
}
