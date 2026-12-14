//
//  Strings.swift
//  burin
//
//  Centralized user-facing strings, organized for future localization.
//  Uses String(localized:) so SwiftUI can extract these into .xcstrings catalogs.
//

import Foundation

enum L10n {

    // MARK: - Dynamic shortcut helper

    /// Format a tooltip with the current keybinding: "Open Folder (⌘O)"
    /// Falls back to the label alone if no binding is configured.
    @MainActor
    static func withShortcut(_ label: String, for action: KeybindingAction) -> String {
        if let binding = KeybindingsManager.shared.binding(for: action) {
            return "\(label) (\(binding.displayString))"
        }
        return label
    }

    /// Return just the shortcut display string for a given action, or empty string.
    @MainActor
    static func shortcut(for action: KeybindingAction) -> String {
        KeybindingsManager.shared.binding(for: action)?.displayString ?? ""
    }
}
