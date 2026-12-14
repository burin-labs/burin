//
//  MCPConnectionTypes.swift
//  burin
//

import Foundation

struct HarnMCPAuthorizeResult: Equatable {
    let authorizeURL: String
    let state: String
}

struct HarnMCPOAuthCallbackResult: Equatable {
    let expiresAt: Date?
    /// Human-readable "logged in as …" identity for the authorized account, when
    /// Harn resolved one (harn#3350). `nil` when the server has no identity
    /// recipe or none could be rendered.
    var displayIdentity: String?
}

struct LegacyLocalOAuthToken: Codable, Equatable {
    let accessToken: String
    let refreshToken: String?
    let expiresAt: Date?
    let tokenEndpoint: String
    let clientID: String
    let clientSecret: String?
    let resource: String
}

struct HarnMCPDiscoveryReport: Decodable, Equatable {
    let found: Bool
    let source: String
    let descriptor: HarnMCPDiscoveryDescriptor?
}

struct HarnMCPDiscoveryDescriptor: Decodable, Equatable {
    let name: String
    let description: String
    let icon: String?
    let endpoint: String
}

enum MCPConnectionError: LocalizedError {
    case harnBinaryNotFound
    case invalidACPResponse(String)
    case acpError(String)
    case processExited
    case processLaunchFailed(String)
    case processReadFailed(String)
    case processWriteFailed(String)
    case requestTimedOut(String)

    var errorDescription: String? {
        switch self {
        case .harnBinaryNotFound:
            return String(localized: "Harn binary not found. Run scripts/fetch-harn.sh or set BURIN_HARN_BINARY.")
        case .invalidACPResponse(let message),
             .acpError(let message),
             .processLaunchFailed(let message),
             .processReadFailed(let message),
             .processWriteFailed(let message),
             .requestTimedOut(let message):
            return message
        case .processExited:
            return String(localized: "Harn MCP authorization process exited.")
        }
    }
}

extension Optional where Wrapped == String {
    var mcpNilIfBlank: String? {
        self?.mcpNilIfBlank
    }
}

extension String {
    var mcpNilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
