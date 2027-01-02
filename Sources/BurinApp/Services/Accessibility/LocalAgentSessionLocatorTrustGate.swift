//
//  LocalAgentSessionLocatorTrustGate.swift
//  burin
//
//  Asks before a link connects Burin to a server.
//

import Foundation
import AppKit
import BurinCore

@MainActor
enum LocalAgentSessionLocatorTrustGate {

    /// A link that names a server or carries a token. Without either it only
    /// shows a session on the server already set.
    nonisolated static func requiresConfirmation(_ locator: LocalAgentSessionLocator) -> Bool {
        locator.serverURL != nil || locator.apiKey?.isEmpty == false
    }

    /// Asks the person whether to connect, and waits for the answer.
    static func confirm(locator: LocalAgentSessionLocator) -> Bool {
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

        return alert.runModal() == .alertFirstButtonReturn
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
