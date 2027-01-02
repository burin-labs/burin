//
//  Strings+LocalAgentAttach.swift
//  burin
//

import Foundation

extension L10n {
    enum LocalAgentAttach {
        static let windowTitle = String(localized: "Attach to Local Agent Server")
        static let menuLabel = String(localized: "Attach to Local Agent Server…")
        static let descriptionHint = String(localized: "Attach to a running burin serve instance to inspect sessions, events, and respond to permission requests as a peer client.")
        static let baseURLLabel = String(localized: "Base URL")
        static let baseURLPlaceholder = String(localized: "http://127.0.0.1:8787")
        static let tokenLabel = String(localized: "API token")
        static let tokenPlaceholder = String(localized: "Optional bearer token")
        static let tokenName = String(localized: "local agent server")
        static func tokenFromEnvironment(_ variable: String) -> String {
            String(localized: "Using the token from \(variable). It is not saved.")
        }
        static let tokenNotChecked = String(localized: "Burin could not check for a saved token. Nothing was changed.")
        static let removeSavedToken = String(localized: "Remove saved token")
        static let connect = String(localized: "Connect")
        static let reconnect = String(localized: "Reconnect")
        static let refresh = String(localized: "Refresh")
        static let disconnect = String(localized: "Disconnect")
        static let statusIdle = String(localized: "Not connected")
        static let statusConnecting = String(localized: "Connecting…")
        static let statusConnected = String(localized: "Connected")
        static let sessionsHeader = String(localized: "Sessions")
        static let eventsHeader = String(localized: "Recent events")
        static let permissionRequestsHeader = String(localized: "Pending permission requests")
        static let noSessions = String(localized: "No sessions yet. Use burin attach or send a task from another client.")
        static let noEvents = String(localized: "No recent events.")
        static let noPermissionRequests = String(localized: "No pending permission requests.")
        static let approve = String(localized: "Approve")
        static let deny = String(localized: "Deny")
        static let attachSession = String(localized: "Attach session to conversation")
        static let copySessionID = String(localized: "Copy session ID")
        static let copyEventJSON = String(localized: "Copy event JSON")
        static let serverHealth = String(localized: "Server")
        static let serverProtocol = String(localized: "Protocol")
        static let lastRefreshed = String(localized: "Last refreshed")
        static let neverRefreshed = String(localized: "Never refreshed")
        static let focusedSessionPrefix = String(localized: "Focused session")
    }
}
