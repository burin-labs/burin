import Foundation

public enum LocalAgentSessionClientMode: String, Sendable, Equatable {
    case observer
    case controller
}

public struct LocalAgentLiveClient: Sendable, Equatable, Identifiable {
    public var id: String { clientID }

    public let clientID: String
    public let mode: LocalAgentSessionClientMode
    public let attachedAt: String
    public let lastSeenAt: String
    public let promptInjection: Bool
    public let permissionRouting: Bool
    public let metadata: ACPValue

    public init(
        clientID: String,
        mode: LocalAgentSessionClientMode,
        attachedAt: String,
        lastSeenAt: String,
        promptInjection: Bool,
        permissionRouting: Bool,
        metadata: ACPValue
    ) {
        self.clientID = clientID
        self.mode = mode
        self.attachedAt = attachedAt
        self.lastSeenAt = lastSeenAt
        self.promptInjection = promptInjection
        self.permissionRouting = permissionRouting
        self.metadata = metadata
    }
}

public struct LocalAgentLiveClientState: Sendable, Equatable {
    public let client: LocalAgentLiveClient?
    public let previousControllerID: String?
    public let activeControllerID: String?
    public let clients: [LocalAgentLiveClient]

    public init(
        client: LocalAgentLiveClient?,
        previousControllerID: String?,
        activeControllerID: String?,
        clients: [LocalAgentLiveClient]
    ) {
        self.client = client
        self.previousControllerID = previousControllerID
        self.activeControllerID = activeControllerID
        self.clients = clients
    }
}

public enum LocalAgentTaskMessageKind: String, Sendable, Equatable {
    case input
}

public extension LocalAgentServerClient {
    /// Register a peer against Harn's live-session ownership contract.
    /// Harn owns the observer/controller defaults for prompt injection and
    /// permission routing; this adapter deliberately does not copy that policy.
    func attachLiveClient(
        sessionID: String,
        clientID: String,
        mode: LocalAgentSessionClientMode,
        takeover: Bool = false,
        metadata: [String: ACPValue] = [:]
    ) async throws -> LocalAgentLiveClientState {
        var payload: [String: ACPValue] = [
            "client_id": .string(clientID),
            "mode": .string(mode.rawValue),
            "takeover": .bool(takeover)
        ]
        if !metadata.isEmpty {
            payload["metadata"] = .object(metadata)
        }
        let value = try await requestJSON(
            method: "POST",
            path: "/v1/sessions/\(Self.livePathComponent(sessionID))/attach",
            payload: .object(payload)
        )
        return try Self.liveClientState(from: value)
    }

    func listLiveClients(sessionID: String) async throws -> [LocalAgentLiveClient] {
        let value = try await requestJSON(
            method: "GET",
            path: "/v1/sessions/\(Self.livePathComponent(sessionID))/live-clients"
        )
        let data = value.objectValue?["data"]?.arrayValue ?? []
        return try data.map(Self.liveClient(from:))
    }

    /// Send active-turn text through Harn's canonical task-message path.
    /// Cancellation and permission responses retain their typed endpoints.
    @discardableResult
    func sendTaskMessage(
        taskID: String,
        kind: LocalAgentTaskMessageKind,
        text: String,
        metadata: [String: ACPValue] = [:]
    ) async throws -> String {
        var message: [String: ACPValue] = [
            "role": .string("user"),
            "parts": .array([
                .object([
                    "type": .string("text"),
                    "text": .string(text),
                    "visibility": .string("public")
                ])
            ])
        ]
        if !metadata.isEmpty {
            message["metadata"] = .object(metadata)
        }
        let value = try await requestJSON(
            method: "POST",
            path: "/v1/tasks/\(Self.livePathComponent(taskID))/messages",
            payload: .object([
                "kind": .string(kind.rawValue),
                "message": .object(message)
            ])
        )
        guard let id = value.objectValue?["id"]?.stringValue else {
            throw LocalAgentServerError.missingField("id")
        }
        return id
    }

    static func livePathComponent(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func liveClientState(from value: ACPValue) throws -> LocalAgentLiveClientState {
        guard let object = value.objectValue else {
            throw LocalAgentServerError.decode("Expected live-client state object")
        }
        let client = try object["client"].flatMap { rawClient in
            rawClient == .null ? nil : try liveClient(from: rawClient)
        }
        let clients = try (object["clients"]?.arrayValue ?? []).map(liveClient(from:))
        return LocalAgentLiveClientState(
            client: client,
            previousControllerID: object["previous_controller_id"]?.stringValue,
            activeControllerID: object["active_controller_id"]?.stringValue,
            clients: clients
        )
    }

    private static func liveClient(from value: ACPValue) throws -> LocalAgentLiveClient {
        guard let object = value.objectValue,
              let clientID = object["client_id"]?.stringValue,
              let modeRaw = object["mode"]?.stringValue,
              let mode = LocalAgentSessionClientMode(rawValue: modeRaw),
              let attachedAt = object["attached_at"]?.stringValue,
              let lastSeenAt = object["last_seen_at"]?.stringValue,
              let promptInjection = object["prompt_injection"]?.boolValue,
              let permissionRouting = object["permission_routing"]?.boolValue
        else {
            throw LocalAgentServerError.decode("Invalid live-session client")
        }
        return LocalAgentLiveClient(
            clientID: clientID,
            mode: mode,
            attachedAt: attachedAt,
            lastSeenAt: lastSeenAt,
            promptInjection: promptInjection,
            permissionRouting: permissionRouting,
            metadata: object["metadata"] ?? .object([:])
        )
    }
}
