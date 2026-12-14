//
//  LocalAgentSessionLocatorTrustGate.swift
//  burin
//
//  F4 mitigation. A burin://session/<id>?server=<url>&token=<api_key>
//  URL handed to the OS by any browser, mail client, or chat app would
//  otherwise silently re-aim the attach window at the supplied server
//  with the supplied bearer token. Confirm with the user before adopting
//  any locator that isn't a plain loopback handoff.
//
//  Trust rules:
//    * No `server=` AND no `token=`  → no confirmation needed.
//    * `server=` resolves to loopback (localhost / 127.x / ::1) AND no
//      `token=` is present → no confirmation needed (the attach window's
//      own UI is the trust boundary at that point).
//    * Otherwise (off-loopback server, or any token at all) → modal
//      "Connect to <host>? It will receive your code and prompts."
//

import Foundation
import AppKit
import BurinCore

@MainActor
enum LocalAgentSessionLocatorTrustGate {

    /// Returns true if the locator should require user confirmation before
    /// the attach window adopts it.
    nonisolated static func requiresConfirmation(_ locator: LocalAgentSessionLocator) -> Bool {
        // Any token at all = require confirmation. The token gives whoever
        // built the URL the ability to drive the host's API on behalf of
        // the user, so a deeplink that carries one is always a credential
        // handoff worth confirming.
        if let token = locator.apiKey, !token.isEmpty {
            return true
        }
        guard let server = locator.serverURL else {
            // No server override → adopting locator just focuses a session
            // on the user's already-configured server. Safe.
            return false
        }
        return !Self.isLoopbackHost(server.host)
    }

    /// Show a modal sheet asking the user whether to adopt the locator. The
    /// completion handler is invoked on the main actor with the user's
    /// decision. The modal is intentionally synchronous (NSAlert.runModal)
    /// because it gates a security-relevant action.
    static func confirm(
        locator: LocalAgentSessionLocator,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Connect to this Burin server?")

        let hostDescription: String
        if let host = locator.serverURL?.host, !host.isEmpty {
            hostDescription = host
        } else if let absolute = locator.serverURL?.absoluteString, !absolute.isEmpty {
            hostDescription = absolute
        } else {
            hostDescription = "the configured server"
        }

        var informative = "A link asked Burin to connect to \(hostDescription). " +
            "Once you accept, it will receive your prompts and code from this attach window."
        if locator.apiKey?.isEmpty == false {
            informative += "\n\nThe link also supplied a bearer token. " +
                "Only accept if you trust the source of the link."
        }
        alert.informativeText = informative
        alert.addButton(withTitle: String(localized: "Connect"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        let response = alert.runModal()
        completion(response == .alertFirstButtonReturn)
    }

    /// Loopback host detection — accepts the common spellings the OS may
    /// hand back from URL parsing.
    nonisolated static func isLoopbackHost(_ host: String?) -> Bool {
        guard let raw = host?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        let lower = raw.lowercased()
        if lower == "localhost" || lower == "ip6-localhost" {
            return true
        }
        if lower == "::1" || lower == "[::1]" {
            return true
        }
        // IPv4 loopback (127.0.0.0/8)
        if lower.hasPrefix("127.") {
            let parts = lower.split(separator: ".")
            if parts.count == 4, parts.allSatisfy({ Int($0) != nil }) {
                return true
            }
        }
        return false
    }
}
