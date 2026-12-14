//
//  HarnpackTrustAlert.swift
//  BurinApp
//
//  NSAlert wrapper rendering the trust dialog for an incoming
//  `.harnpack` import (issue #909). Shows the bundle id + version,
//  the signing key id + fingerprint when present (today's harn-v0.8.25
//  packs ship unsigned — every bundle goes through the "unsigned"
//  branch until E6.3 lands signing), the prior trust record when one
//  exists, and three buttons: Allow & remember, Allow once, Cancel.
//

import AppKit
import BurinCore
import Foundation

@MainActor
enum HarnpackTrustAlert {

    static func show(request: HarnpackTrustRequest) -> HarnpackTrustDecision {
        let alert = NSAlert()
        let thirdPartyExtension = request.isExtension && !request.isFirstParty
        alert.alertStyle = (request.isUnsigned || thirdPartyExtension) ? .warning : .informational
        alert.messageText =
            request.isExtension
            ? (request.isFirstParty
                ? L10n.Extensions.installExtensionTitle(publisher: request.publisher ?? request.bundleId)
                : L10n.Extensions.installThirdPartyTitle)
            : (request.isUnsigned ? "Trust unsigned .harnpack?" : "Trust signature key?")
        alert.informativeText = informativeBody(for: request)

        // NSAlert renders the FIRST button as the default. Make the
        // explicit "Cancel" the default so users can hit Return to
        // back out — matching the destructive-op convention in
        // `Sources/BurinApp/Services/Editor/UnsavedChangesManager.swift`.
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Allow once"))
        let rememberTitle = request.isUnsigned
            ? "Allow and remember override"
            : "Trust this key"
        alert.addButton(withTitle: rememberTitle)

        let response = alert.runModal()
        // NSAlert.firstButtonReturn == .alertFirstButtonReturn, etc.
        switch response {
        case .alertSecondButtonReturn:
            return .allowOnce
        case .alertThirdButtonReturn:
            return .allowAndRemember
        default:
            return .deny
        }
    }

    private static func informativeBody(for request: HarnpackTrustRequest) -> String {
        var lines: [String] = []
        lines.append("Bundle:   \(request.bundleId) v\(request.bundleVersion)")
        if let sig = request.signedFor {
            lines.append("Key id:   \(sig.keyId)")
            if let fingerprint = sig.fingerprint {
                lines.append("Fingerprint: \(fingerprint)")
            }
            if let algorithm = sig.algorithm {
                lines.append("Algorithm: \(algorithm)")
            }
        } else {
            lines.append("Signature: (none — unsigned bundle)")
            lines.append("")
            lines.append("Signed packs land in Harn E6.3. Until then, every harnpack ships unsigned.")
            lines.append("Accept and remember the override to skip this prompt for future unsigned bundles.")
        }
        if request.isExtension {
            lines.append("")
            if let publisher = request.publisher {
                lines.append(L10n.Extensions.publisherLine(name: publisher, firstParty: request.isFirstParty))
            }
            if !request.isFirstParty {
                lines.append(L10n.Extensions.thirdPartyAccessWarning)
            }
            if request.requestedScopes.isEmpty {
                lines.append(L10n.Extensions.requestedAccessNone)
            } else {
                lines.append(L10n.Extensions.requestedAccessHeader)
                for scope in request.requestedScopes {
                    lines.append(L10n.Extensions.requestedAccessItem(scope))
                }
            }
        }
        if let prior = request.previousEntry {
            lines.append("")
            lines.append("First seen: \(prior.firstSeenAt)")
            lines.append("Last used:  \(prior.lastUsedAt)")
        }
        return lines.joined(separator: "\n")
    }
}
