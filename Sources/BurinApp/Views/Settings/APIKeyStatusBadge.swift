//
//  APIKeyStatusBadge.swift
//  BurinApp
//
//  The status line under a provider's key field in Settings.
//

import Foundation
import BurinCore

/// What the key field reports about a provider, derived from the same
/// credential resolution a turn performs.
///
/// Split from the view because the pane's claim is the thing worth pinning: it
/// told users a key was ready while the session that had to use it disagreed
/// (bc#6651, bc#6656). A `@State`-driven SwiftUI body cannot be exercised
/// headlessly; this can.
enum APIKeyStatusBadge: Equatable {
    /// Nothing resolved. The field shows no status line at all, because a user
    /// who has not added a key does not need to be told so twice.
    case none
    case ready(String)
    case problem(String)

    /// Look a provider's row up by the catalog key `HarnLLMEnvironment` reports
    /// under, so the pane never keeps its own provider-name table.
    static func badge(
        for provider: LLMProviderType,
        in readiness: [String: HarnLLMEnvironment.CredentialReadiness]
    ) -> APIKeyStatusBadge {
        badge(for: readiness[provider.harnName] ?? .absent)
    }

    static func badge(
        for readiness: HarnLLMEnvironment.CredentialReadiness
    ) -> APIKeyStatusBadge {
        switch readiness {
        case .absent:
            return .none
        case .usable(let supply):
            return .ready(readyText(supply))
        case .blockedByDisabledCredentialAccess:
            return .problem(SettingsL10n.APIKeys.keyCannotReachTasks)
        }
    }

    /// Named by source rather than by a single "saved" claim. A key that came
    /// from the process environment is not saved anywhere, and telling its
    /// owner it was sends them looking for a stored value to change.
    private static func readyText(_ supply: HarnLLMEnvironment.CredentialSupply) -> String {
        switch supply {
        case .processEnvironment:
            return SettingsL10n.APIKeys.keyFromEnvironment
        case .environmentFile(let path):
            // The file that answered, never a guess at which kind of file it was.
            return SettingsL10n.APIKeys.keyFromFile((path as NSString).abbreviatingWithTildeInPath)
        case .saved:
            return SettingsL10n.APIKeys.keySaved
        }
    }
}
