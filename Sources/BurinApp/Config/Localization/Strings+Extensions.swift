//
//  Strings+Extensions.swift
//  burin
//
//  Centralized, localizable user-facing strings for the extension ecosystem
//  (browser, marketplace, install consent, recommender). Uses String(localized:)
//  with interpolation so SwiftUI extracts them — including format arguments —
//  into the .xcstrings catalog.
//

import Foundation

extension L10n {
    enum Extensions {
        // MARK: Browser chrome
        static let title = String(localized: "Extensions")
        static let done = String(localized: "Done")
        static let rescanHelp = String(localized: "Rescan extensions")
        static let tabInstalled = String(localized: "Installed")
        static let tabMarketplace = String(localized: "Marketplace")
        static func installedCount(_ count: Int) -> String {
            String(localized: "\(count) installed")
        }
        static func byPublisher(_ publisher: String) -> String {
            String(localized: "by \(publisher)")
        }
        static func versionLabel(_ version: String) -> String {
            String(localized: "v\(version)")
        }
        static func scopeBullet(_ scope: String) -> String {
            String(localized: "• \(scope)")
        }
        static func errorCount(_ count: Int) -> String {
            String(localized: "Errors: \(count)")
        }

        // MARK: Empty / selection states
        static let emptyTitle = String(localized: "No extensions installed")
        static let emptyHint = String(localized: "Add extensions to ~/.burin/extensions/")
        static let selectPrompt = String(localized: "Select an extension")

        // MARK: Detail
        static let contributions = String(localized: "Contributions")
        static let themesSection = String(localized: "Themes")
        static let commandsSection = String(localized: "Commands")
        static let otherSection = String(localized: "Other")
        static let location = String(localized: "Location")
        static let firstPartyBadge = String(localized: "First-party")
        static let requestedPermissions = String(localized: "Requested permissions")
        static let active = String(localized: "Active")
        static let apply = String(localized: "Apply")
        static let deactivate = String(localized: "Deactivate")
        static let thirdPartyRowHelp = String(
            localized: "Third-party extension — review its requested permissions before enabling.")

        // MARK: Marketplace
        static let marketplaceLoading = String(localized: "Loading marketplace…")
        static let marketplaceEmpty = String(localized: "No packages in the registry.")
        static let installedBadge = String(localized: "Installed")
        static let get = String(localized: "Get")
        static let getHelp = String(
            localized: "Open the package repository (one-click install is a follow-up).")
        static let details = String(localized: "Details")
        static let connectorBadge = String(localized: "connector")
        static let recommendedBadge = String(localized: "recommended")
        static let marketplaceFailedTitle = String(localized: "Couldn't load the marketplace")
        static let retry = String(localized: "Retry")

        // MARK: Recommender
        static func projectRecommends(count: Int, names: String) -> String {
            String(
                localized:
                    "This project recommends extensions (\(count)): \(names). Open Extensions → Marketplace to review."
            )
        }
        static let recommendationOverflow = String(localized: ", …")

        // MARK: Preview
        static let previewUnavailable = String(localized: "Preview unavailable.")
        static func previewSummary(fileName: String) -> String {
            String(localized: "Preview for \(fileName)")
        }

        // MARK: Install trust / scope consent
        static func installExtensionTitle(publisher: String) -> String {
            String(localized: "Install extension “\(publisher)”?")
        }
        static let installThirdPartyTitle = String(localized: "Install third-party extension?")
        static func publisherLine(name: String, firstParty: Bool) -> String {
            firstParty
                ? String(localized: "Publisher: \(name) (first-party)")
                : String(localized: "Publisher: \(name)")
        }
        static let thirdPartyAccessWarning = String(
            localized: "⚠️ Third-party extension — review the requested access below before allowing.")
        static let requestedAccessNone = String(localized: "Requested access: none")
        static let requestedAccessHeader = String(localized: "Requested access:")
        static func requestedAccessItem(_ scope: String) -> String {
            String(localized: "  • \(scope)")
        }
    }
}
