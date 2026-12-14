//
//  ConversationLanguagePreference.swift
//  BurinApp
//
//  Reads/writes the user's conversation-language preference and applies
//  the AppleLanguages override that drives static `.xcstrings` catalog
//  resolution at app launch.
//

import Foundation
import BurinCore

enum ConversationLanguagePreference {
    static let defaultsKey: String = "burin_conversationLanguage"

    /// Read the persisted preference. Defaults to `.system` when nothing
    /// has been set — that matches the historical "follow the OS" behavior.
    static func load() -> ConversationLanguage {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let value = ConversationLanguage(rawValue: raw) else {
            return .system
        }
        return value
    }

    /// Persist the preference and update the AppleLanguages override so
    /// the next launch picks the right `.xcstrings` catalog. Returns
    /// `true` when a static-strings restart hint should be shown to the
    /// user (the persisted value changed in a way that affects bundle
    /// localization).
    @discardableResult
    static func save(_ value: ConversationLanguage) -> Bool {
        let previous = load()
        let changedFromPersisted = previous != value
        UserDefaults.standard.set(value.rawValue, forKey: defaultsKey)
        let restartRequired = applyAppleLanguagesOverride(for: value)
        return changedFromPersisted || restartRequired
    }

    /// Apply the AppleLanguages override based on the supplied preference.
    /// Called once on app launch (before SwiftUI initializes its scenes)
    /// and again whenever the picker changes. Returns `true` when the
    /// override actually changed — callers use this to decide whether to
    /// surface a "restart to apply" hint.
    @discardableResult
    static func applyAppleLanguagesOverride(for value: ConversationLanguage) -> Bool {
        let defaults = UserDefaults.standard
        let existing = defaults.array(forKey: "AppleLanguages") as? [String] ?? []
        switch value {
        case .system:
            // Defer to the host locale by removing any override we
            // previously installed. Existing array entries authored by
            // the user via System Settings are left alone.
            if existing.first == storedFirstOverride() {
                defaults.removeObject(forKey: "AppleLanguages")
                forgetStoredFirstOverride()
                return true
            }
            return false
        default:
            let resolved = ConversationLanguage.resolved(from: value)
            let code = resolved.code
            if existing.first == code {
                return false
            }
            // Move the preferred code to the front, preserving the rest
            // as fallbacks so missing translations resolve to the user's
            // historical chain (e.g. fr → en).
            var next = existing.filter { $0 != code }
            next.insert(code, at: 0)
            defaults.set(next, forKey: "AppleLanguages")
            rememberStoredFirstOverride(code)
            return true
        }
    }

    /// Apply the persisted preference at app launch. Idempotent.
    static func applyAtLaunch() {
        applyAppleLanguagesOverride(for: load())
    }

    // MARK: - Stored override bookkeeping

    private static let storedFirstOverrideKey: String = "burin_conversationLanguageAppleLanguagesFirst"

    private static func storedFirstOverride() -> String? {
        UserDefaults.standard.string(forKey: storedFirstOverrideKey)
    }

    private static func rememberStoredFirstOverride(_ code: String) {
        UserDefaults.standard.set(code, forKey: storedFirstOverrideKey)
    }

    private static func forgetStoredFirstOverride() {
        UserDefaults.standard.removeObject(forKey: storedFirstOverrideKey)
    }
}
