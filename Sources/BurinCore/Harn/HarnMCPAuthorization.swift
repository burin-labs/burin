//
//  HarnMCPAuthorization.swift
//  BurinCore
//

import Foundation

func displayServerName(_ server: String) -> String {
    let trimmed = server.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? "MCP server" : trimmed
}

public struct HarnMCPAuthorizationLink: Sendable, Equatable {
    public let server: String
    public let resource: String
    public let scope: String?
    public let authorizeURL: String
    public let state: String

    public var serverNameForDisplay: String { displayServerName(server) }

    public init(
        server: String,
        resource: String,
        scope: String? = nil,
        authorizeURL: String,
        state: String
    ) {
        self.server = server
        self.resource = resource
        self.scope = scope?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.authorizeURL = authorizeURL
        self.state = state
    }
}

public struct HarnMCPOAuthCallbackCompletion: Sendable, Equatable {
    public let state: String
    public let server: String
    public let resource: String
    public let expiresAt: Date?

    public var serverNameForDisplay: String { displayServerName(server) }

    public init(state: String, server: String, resource: String, expiresAt: Date? = nil) {
        self.state = state
        self.server = server
        self.resource = resource
        self.expiresAt = expiresAt
    }
}

public enum HarnMCPOAuthCallbackOutcome: Sendable, Equatable {
    case notHandled
    case completed(HarnMCPOAuthCallbackCompletion)
    case failed(state: String, message: String)
}

public actor HarnMCPOAuthCallbackRegistry {
    public typealias Handler = @Sendable (String) async throws -> HarnMCPOAuthCallbackCompletion

    public static let shared = HarnMCPOAuthCallbackRegistry()

    private var handlers: [String: Handler] = [:]

    public func register(state: String, handler: @escaping Handler) {
        let normalizedState = state.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedState.isEmpty else { return }
        handlers[normalizedState] = handler
    }

    public func unregister(state: String) {
        handlers.removeValue(forKey: state.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public func complete(redirectURL: URL) async -> HarnMCPOAuthCallbackOutcome {
        guard let state = Self.state(from: redirectURL),
              let handler = handlers.removeValue(forKey: state) else {
            return .notHandled
        }
        do {
            let completion = try await handler(redirectURL.absoluteString)
            return .completed(completion)
        } catch {
            return .failed(state: state, message: error.localizedDescription)
        }
    }

    public nonisolated static func state(from redirectURL: URL) -> String? {
        guard redirectURL.scheme == "burin",
              redirectURL.host == "mcp",
              redirectURL.path == "/oauth" else {
            return nil
        }
        return URLComponents(url: redirectURL, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first { $0.name == "state" }?
            .value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
    }
}
