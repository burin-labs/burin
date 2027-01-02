//
//  LocalAgentServerClient.swift
//  BurinCore
//
//  REST client for the private server that saved chats are read and edited
//  through. `ProjectSessionServer` starts it and hands out the client.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum LocalAgentServerError: Error, LocalizedError, Equatable {
    case requestFailed(statusCode: Int, body: String)
    case transport(String)
    case decode(String)
    case missingField(String)

    public var errorDescription: String? {
        switch self {
        case .requestFailed(let statusCode, let body):
            return "The saved-session server returned HTTP \(statusCode): \(body.prefix(200))"
        case .transport(let detail):
            return "Saved-session server error: \(detail)"
        case .decode(let detail):
            return "Failed to decode the saved-session server's response: \(detail)"
        case .missingField(let name):
            return "The saved-session server sent a response without \(name)"
        }
    }
}

/// Product-facing names for Harn's generated semantic timeline contract.
/// The wire shape and forward-compatible node vocabulary remain Harn-owned.
public typealias LocalAgentSessionTimelineSnapshot = HarnSessionTimelineSnapshot
public typealias LocalAgentSessionTimelineNode = HarnSessionTimelineNode

public struct LocalAgentServerClient: Sendable {
    public let baseURL: URL
    public let apiKey: String?
    public let httpClient: HarnAgentsHTTPClient
    public let protocolVersion: String

    private let decoder: JSONDecoder
    private let encoder: JSONEncoder

    public static let defaultProtocolVersion = HarnAgentsProtocol.version

    public init(
        baseURL: URL,
        apiKey: String? = nil,
        protocolVersion: String = LocalAgentServerClient.defaultProtocolVersion,
        httpClient: HarnAgentsHTTPClient = URLSessionHarnAgentsHTTPClient()
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey?.trimmedNonEmpty
        self.protocolVersion = protocolVersion
        self.httpClient = httpClient
        self.decoder = JSONDecoder()
        self.encoder = JSONEncoder()
    }

    /// Asks for one chat, so that the server answers and the project's store exists.
    public func openStore() async throws {
        _ = try await sendRaw(method: "GET", path: "/v1/sessions?limit=1", body: nil)
    }

    /// Update metadata through Harn's canonical session-store adapter.
    ///
    /// `titlePinned` carries the caller's INTENT about the name, and omitting
    /// it is meaningful rather than merely tidy. The canonical store treats a
    /// title write that names no pin intent as derived, so it yields to a name
    /// a person set; a write that pins it wins and keeps winning. Pass `true`
    /// only when a person typed the name. Burin used to always omit it, which
    /// made every rename from the IDE clobberable by the next generated name.
    public func updateCanonicalSession(
        sessionID: String,
        title: String? = nil,
        model: String? = nil,
        titlePinned: Bool? = nil
    ) async throws {
        var fields: [String: ACPValue] = [:]
        if let title = title?.trimmedNonEmpty {
            fields["title"] = .string(title)
        }
        if let model = model?.trimmedNonEmpty {
            fields["model"] = .string(model)
        }
        if let titlePinned {
            fields["title_pinned"] = .bool(titlePinned)
        }
        guard !fields.isEmpty else { return }
        let body = try encoder.encode(ACPValue.object(fields))
        _ = try await sendRaw(
            method: "PATCH",
            path: "/v1/session-store/sessions/\(Self.pathComponent(sessionID))",
            body: body
        )
    }

    /// Remove a session and its messages from the canonical store at once,
    /// whatever the retention setting. One that is already gone counts as removed.
    public func deleteCanonicalSession(sessionID: String) async throws {
        do {
            _ = try await sendRaw(
                method: "DELETE",
                path: "/v1/session-store/sessions/\(Self.pathComponent(sessionID))/hard_delete",
                body: nil
            )
        } catch LocalAgentServerError.requestFailed(statusCode: 404, _) {
            return
        }
    }

    /// Read Harn's semantic timeline projection. Product clients consume these
    /// nodes instead of interpreting raw stored event kinds independently.
    public func fetchCanonicalSessionTimeline(
        sessionID: String,
        limit: Int = 100_000
    ) async throws -> LocalAgentSessionTimelineSnapshot {
        let data = try await sendRaw(
            method: "GET",
            path: "/v1/session-store/sessions/\(Self.pathComponent(sessionID))/timeline?limit=\(max(1, min(limit, 100_000)))",
            body: nil
        )
        do {
            return try decoder.decode(LocalAgentSessionTimelineSnapshot.self, from: data)
        } catch {
            throw LocalAgentServerError.decode(error.localizedDescription)
        }
    }

    public func fetchCanonicalSessionRecap(sessionID: String, limit: Int = 4096) async throws -> HarnSessionRecapAvailability {
        let data = try await sendRaw(
            method: "GET",
            path: "/v1/session-store/sessions/\(Self.pathComponent(sessionID))/recap?limit=\(max(1, min(limit, 32768)))",
            body: nil
        )
        do { return try decoder.decode(HarnSessionRecapAvailability.self, from: data) } catch { throw LocalAgentServerError.decode(error.localizedDescription) }
    }

    /// Append a product annotation without inventing a second persistence
    /// authority. Harn assigns the stable event id and projects the custom
    /// kind into every timeline consumer.
    public func appendCanonicalSessionEvent(
        sessionID: String,
        customType: String,
        payload: [String: ACPValue],
        actor: String = "user"
    ) async throws -> Int {
        let body = try encoder.encode(ACPValue.object([
            "kind": .object([
                "kind": .string("custom"),
                "type": .string(customType)
            ]),
            "payload": .object(payload),
            "actor": .string(actor)
        ]))
        let data = try await sendRaw(
            method: "POST",
            path: "/v1/session-store/sessions/\(Self.pathComponent(sessionID))/events",
            body: body
        )
        let value = try decodeJSON(data)
        guard let eventID = value.objectValue?["event_id"]?.intValue else {
            throw LocalAgentServerError.missingField("event_id")
        }
        return eventID
    }

    public func fetchCanonicalHistoryBoundaries(sessionID: String) async throws -> HarnCanonicalHistoryBoundaries {
        let path = "/v1/session-store/sessions/\(Self.pathComponent(sessionID))/boundaries"
        let data = try await sendRaw(method: "GET", path: path, body: nil)
        return try decoder.decode(HarnCanonicalHistoryBoundaries.self, from: data)
    }

    // MARK: - HTTP plumbing

    func sendRaw(method: String, path: String, body: Data?) async throws -> Data {
        var request = URLRequest(url: endpoint(path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(protocolVersion, forHTTPHeaderField: "Harn-Agents-Protocol-Version")
        if let key = apiKey {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await httpClient.data(for: request)
        } catch {
            throw LocalAgentServerError.transport(error.localizedDescription)
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw LocalAgentServerError.requestFailed(
                statusCode: http.statusCode,
                body: String(data: data, encoding: .utf8) ?? ""
            )
        }
        return data
    }

    private func decodeJSON(_ data: Data) throws -> ACPValue {
        if data.isEmpty { return .object([:]) }
        do {
            return try decoder.decode(ACPValue.self, from: data)
        } catch {
            throw LocalAgentServerError.decode(String(describing: error))
        }
    }

    private func endpoint(_ path: String) -> URL {
        let base = baseURL.absoluteString.trimmedTrailingSlash
        let suffix = path.hasPrefix("/") ? String(path.dropFirst()) : path
        return URL(string: "\(base)/\(suffix)") ?? baseURL
    }

    private static func pathComponent(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

// MARK: - Internal helpers

private extension String {
    var trimmedTrailingSlash: String {
        var copy = self
        while copy.hasSuffix("/") {
            copy.removeLast()
        }
        return copy
    }
}
