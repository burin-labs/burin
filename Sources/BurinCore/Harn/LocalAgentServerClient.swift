//
//  LocalAgentServerClient.swift
//  BurinCore
//
//  Cross-platform REST client for a locally running Harn Agents API
//  server (i.e. the one started by `burin serve`). The TUI/headless/web
//  surfaces use the same OpenAPI contract; this Swift client gives the
//  native IDE a peer attach surface without duplicating the runtime.
//
//  The wire vocabulary is the canonical Harn Agents API; the typed
//  wrappers here only carry the fields the IDE renders. Anything we do
//  not parse is preserved verbatim on `raw` so view code can fall back
//  to the JSON envelope.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum LocalAgentServerError: Error, LocalizedError, Equatable {
    case invalidBaseURL(String)
    case requestFailed(statusCode: Int, body: String)
    case transport(String)
    case decode(String)
    case missingField(String)

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL(let value):
            return "Invalid local agent server URL: \(value)"
        case .requestFailed(let statusCode, let body):
            return "Local agent server returned HTTP \(statusCode): \(body.prefix(200))"
        case .transport(let detail):
            return "Local agent server transport error: \(detail)"
        case .decode(let detail):
            return "Failed to decode local agent server response: \(detail)"
        case .missingField(let name):
            return "Local agent server response missing field: \(name)"
        }
    }
}

public struct LocalAgentServerHealth: Sendable, Equatable {
    public let ok: Bool?
    public let status: String?
    public let version: String?

    public init(ok: Bool?, status: String?, version: String?) {
        self.ok = ok
        self.status = status
        self.version = version
    }
}

public struct LocalAgentServerDiscovery: Sendable, Equatable {
    public let protocolVersion: String?
    public let resources: [String: String]

    public init(protocolVersion: String?, resources: [String: String]) {
        self.protocolVersion = protocolVersion
        self.resources = resources
    }
}

public struct LocalAgentSession: Sendable, Equatable, Identifiable {
    public let id: String
    public let workspaceID: String?
    public let createdAt: String?
    public let updatedAt: String?
    public let status: String?
    public let metadata: ACPValue?
    public let raw: ACPValue

    public init(
        id: String,
        workspaceID: String? = nil,
        createdAt: String? = nil,
        updatedAt: String? = nil,
        status: String? = nil,
        metadata: ACPValue? = nil,
        raw: ACPValue
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.status = status
        self.metadata = metadata
        self.raw = raw
    }
}

public struct LocalAgentEvent: Sendable, Equatable, Identifiable {
    public let id: String
    public let type: String?
    public let sessionID: String?
    public let taskID: String?
    public let createdAt: String?
    public let raw: ACPValue

    public init(
        id: String,
        type: String? = nil,
        sessionID: String? = nil,
        taskID: String? = nil,
        createdAt: String? = nil,
        raw: ACPValue
    ) {
        self.id = id
        self.type = type
        self.sessionID = sessionID
        self.taskID = taskID
        self.createdAt = createdAt
        self.raw = raw
    }
}

public struct LocalAgentPermissionRequest: Sendable, Equatable, Identifiable {
    public let id: String
    public let sessionID: String?
    public let toolCallID: String?
    public let toolName: String?
    public let summary: String?
    public let status: String?
    public let createdAt: String?
    public let raw: ACPValue

    public init(
        id: String,
        sessionID: String? = nil,
        toolCallID: String? = nil,
        toolName: String? = nil,
        summary: String? = nil,
        status: String? = nil,
        createdAt: String? = nil,
        raw: ACPValue
    ) {
        self.id = id
        self.sessionID = sessionID
        self.toolCallID = toolCallID
        self.toolName = toolName
        self.summary = summary
        self.status = status
        self.createdAt = createdAt
        self.raw = raw
    }
}

public struct LocalAgentTask: Sendable, Equatable, Identifiable {
    public let id: String
    public let sessionID: String?
    public let workspaceID: String?
    public let status: String?
    public let input: ACPValue?
    public let metadata: ACPValue?
    public let createdAt: String?
    public let updatedAt: String?
    public let raw: ACPValue

    public init(
        id: String,
        sessionID: String? = nil,
        workspaceID: String? = nil,
        status: String? = nil,
        input: ACPValue? = nil,
        metadata: ACPValue? = nil,
        createdAt: String? = nil,
        updatedAt: String? = nil,
        raw: ACPValue
    ) {
        self.id = id
        self.sessionID = sessionID
        self.workspaceID = workspaceID
        self.status = status
        self.input = input
        self.metadata = metadata
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.raw = raw
    }

    public var isTerminal: Bool {
        switch status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "completed", "failed", "cancelled", "canceled":
            return true
        default:
            return false
        }
    }
}

/// Product-facing names for Harn's generated semantic timeline contract.
/// The wire shape and forward-compatible node vocabulary remain Harn-owned.
public typealias LocalAgentSessionTimelineSnapshot = HarnSessionTimelineSnapshot
public typealias LocalAgentSessionTimelineNode = HarnSessionTimelineNode

public struct LocalAgentServerSnapshot: Sendable, Equatable {
    public let baseURL: URL
    public let health: LocalAgentServerHealth
    public let discovery: LocalAgentServerDiscovery
    public let sessions: [LocalAgentSession]
    public let events: [LocalAgentEvent]
    public let permissionRequests: [LocalAgentPermissionRequest]

    public init(
        baseURL: URL,
        health: LocalAgentServerHealth,
        discovery: LocalAgentServerDiscovery,
        sessions: [LocalAgentSession],
        events: [LocalAgentEvent],
        permissionRequests: [LocalAgentPermissionRequest]
    ) {
        self.baseURL = baseURL
        self.health = health
        self.discovery = discovery
        self.sessions = sessions
        self.events = events
        self.permissionRequests = permissionRequests
    }
}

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

    public init(
        baseURLString: String,
        apiKey: String? = nil,
        protocolVersion: String = LocalAgentServerClient.defaultProtocolVersion,
        httpClient: HarnAgentsHTTPClient = URLSessionHarnAgentsHTTPClient()
    ) throws {
        guard let url = URL(string: baseURLString.trimmedTrailingSlash) else {
            throw LocalAgentServerError.invalidBaseURL(baseURLString)
        }
        self.init(
            baseURL: url,
            apiKey: apiKey,
            protocolVersion: protocolVersion,
            httpClient: httpClient
        )
    }

    /// Friendly alias matching the spec language ("attach a client to an
    /// endpoint"). Identical to the `baseURL:` initializer.
    public init(
        endpoint: URL,
        apiKey: String? = nil,
        httpClient: HarnAgentsHTTPClient = URLSessionHarnAgentsHTTPClient()
    ) {
        self.init(baseURL: endpoint, apiKey: apiKey, httpClient: httpClient)
    }

    public func snapshot(limit: Int = 50) async throws -> LocalAgentServerSnapshot {
        async let health = fetchHealth()
        async let discovery = fetchDiscovery()
        async let sessions = listSessions(limit: limit)
        async let events = listRecentEvents(limit: limit)
        async let permissions = listPendingPermissionRequests(limit: limit)
        return try await LocalAgentServerSnapshot(
            baseURL: baseURL,
            health: health,
            discovery: discovery,
            sessions: sessions,
            events: events,
            permissionRequests: permissions
        )
    }

    public func fetchHealth() async throws -> LocalAgentServerHealth {
        let value = try await getJSON("/health")
        let object = value.objectValue ?? [:]
        return LocalAgentServerHealth(
            ok: object["ok"]?.boolValue,
            status: object["status"]?.stringValue,
            version: object["version"]?.stringValue
        )
    }

    public func fetchDiscovery() async throws -> LocalAgentServerDiscovery {
        let value = try await getJSON("/v1")
        let object = value.objectValue ?? [:]
        let resources = (object["resources"]?.objectValue ?? [:])
            .compactMapValues { $0.stringValue }
        return LocalAgentServerDiscovery(
            protocolVersion: object["protocol_version"]?.stringValue
                ?? object["version"]?.stringValue,
            resources: resources
        )
    }

    public func listSessions(limit: Int = 100) async throws -> [LocalAgentSession] {
        let value = try await getJSON("/v1/sessions?limit=\(limit)")
        let data = value.objectValue?["data"]?.arrayValue ?? []
        return data.compactMap(Self.session(from:))
    }

    public func listRecentEvents(limit: Int = 50, sessionID: String? = nil) async throws -> [LocalAgentEvent] {
        var path = "/v1/events?limit=\(limit)"
        if let sessionID, !sessionID.isEmpty {
            path += "&session_id=\(Self.queryValue(sessionID))"
        }
        let value = try await getJSON(path)
        let data = value.objectValue?["data"]?.arrayValue ?? []
        return data.compactMap(Self.event(from:))
    }

    public func listTaskEvents(taskID: String, limit: Int = 100) async throws -> [LocalAgentEvent] {
        let value = try await getJSON(
            "/v1/tasks/\(Self.pathComponent(taskID))/events?limit=\(limit)"
        )
        let data = value.objectValue?["data"]?.arrayValue ?? []
        return data.compactMap(Self.event(from:))
    }

    public func listSessionEvents(sessionID: String, limit: Int = 200, afterEventID: String? = nil) async throws -> [LocalAgentEvent] {
        var path = "/v1/sessions/\(Self.pathComponent(sessionID))/events?limit=\(limit)"
        if let afterEventID, !afterEventID.isEmpty {
            path += "&after=\(Self.queryValue(afterEventID))"
        }
        let value = try await getJSON(path)
        let data = value.objectValue?["data"]?.arrayValue ?? []
        return data.compactMap(Self.event(from:))
    }

    public func listSessionTasks(sessionID: String, limit: Int = 100) async throws -> [LocalAgentTask] {
        let value = try await getJSON(
            "/v1/sessions/\(Self.pathComponent(sessionID))/tasks?limit=\(limit)"
        )
        let data = value.objectValue?["data"]?.arrayValue ?? []
        return data.compactMap(Self.task(from:))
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

    /// Fork canonical chronology at an acknowledged event boundary with the
    /// supplied durable child identity. Native derives its row identity from it.
    public func forkCanonicalSession(
        request: HarnSessionForkRequest,
        childSessionID: String
    ) async throws {
        let parentPath = "/v1/session-store/sessions/\(Self.pathComponent(request.sourceSessionId))"
        let history = try await fetchCanonicalHistoryBoundaries(sessionID: request.sourceSessionId)
        let boundary = try HarnVMBridge.forkBoundary(for: request, history: history)
        let body = try encoder.encode(ACPValue.object([
            "canonical_boundary": try decoder.decode(ACPValue.self, from: encoder.encode(boundary)),
            "child_session_id": .string(childSessionID)
        ]))
        _ = try await sendRaw(
            method: "POST",
            path: parentPath + "/fork",
            body: body
        )
        if let branchName = request.branchName?.trimmedNonEmpty {
            // The new branch has a derived name, independent of its parent's pin.
            try await updateCanonicalSession(sessionID: childSessionID, title: branchName, titlePinned: false)
        }
    }

    public func listPendingPermissionRequests(limit: Int = 100) async throws -> [LocalAgentPermissionRequest] {
        let value = try await getJSON("/v1/permission-requests?limit=\(limit)")
        let data = value.objectValue?["data"]?.arrayValue ?? []
        return data.compactMap(Self.permissionRequest(from:))
    }

    public func fetchSession(sessionID: String) async throws -> LocalAgentSession {
        let value = try await getJSON("/v1/sessions/\(Self.pathComponent(sessionID))")
        guard let session = Self.session(from: value) else {
            throw LocalAgentServerError.missingField("id")
        }
        return session
    }

    public func fetchTask(taskID: String) async throws -> LocalAgentTask {
        let value = try await getJSON("/v1/tasks/\(Self.pathComponent(taskID))")
        guard let task = Self.taskFromPossiblyWrappedResponse(value) else {
            throw LocalAgentServerError.missingField("id")
        }
        return task
    }

    public func submitSessionTask(
        sessionID: String,
        prompt: String,
        projectRoot: String? = nil,
        metadata: [String: ACPValue] = [:]
    ) async throws -> LocalAgentTask {
        let input: [String: ACPValue] = [
            "role": .string("user"),
            "parts": .array([
                .object([
                    "type": .string("text"),
                    "text": .string(prompt),
                    "visibility": .string("public")
                ])
            ])
        ]
        var taskMetadata = metadata
        taskMetadata["source"] = .string("burin-app")
        taskMetadata["launch_kind"] = .string("local_agent_attach")
        if let projectRoot = projectRoot?.trimmedNonEmpty {
            taskMetadata["project_root"] = .string(projectRoot)
        }
        let body = try encoder.encode(ACPValue.object([
            "input": .object(input),
            "metadata": .object(taskMetadata)
        ]))
        let data = try await sendRaw(
            method: "POST",
            path: "/v1/sessions/\(Self.pathComponent(sessionID))/tasks",
            body: body
        )
        let value = try decodeJSON(data)
        guard let task = Self.taskFromPossiblyWrappedResponse(value) else {
            throw LocalAgentServerError.missingField("id")
        }
        return task
    }

    public func cancelTask(taskID: String, reason: String) async throws {
        let body = try encoder.encode(ACPValue.object([
            "reason": .string(reason),
            "source": .string("burin-app")
        ]))
        _ = try await sendRaw(
            method: "POST",
            path: "/v1/tasks/\(Self.pathComponent(taskID))/cancel",
            body: body
        )
    }

    public func respondToPermissionRequest(
        requestID: String,
        approved: Bool,
        reviewer: String = "burin-app",
        notes: String? = nil
    ) async throws {
        var content: [String: ACPValue] = [
            "approved": .bool(approved),
            "outcome": .string(approved ? "approved" : "denied"),
            "reviewer": .string(reviewer),
            "metadata": .object(["source": .string("burin-app")])
        ]
        if let notes = notes?.trimmedNonEmpty {
            content["notes"] = .string(notes)
        }
        let body = try encoder.encode(ACPValue.object(content))
        _ = try await sendRaw(
            method: "POST",
            path: "/v1/permission-requests/\(Self.pathComponent(requestID))/respond",
            body: body
        )
    }

    public func taskStreamConfiguration(taskID: String) -> HarnAgentsTaskStreamConfiguration {
        HarnAgentsTaskStreamConfiguration.taskStream(
            baseURL: baseURL,
            taskID: taskID,
            bearerToken: apiKey,
            protocolVersion: protocolVersion
        )
    }

    public func sessionEventStreamConfiguration(
        sessionID: String,
        afterEventID: String? = nil
    ) -> HarnAgentsTaskStreamConfiguration {
        HarnAgentsTaskStreamConfiguration.sessionEventsStream(
            baseURL: baseURL,
            sessionID: sessionID,
            bearerToken: apiKey,
            protocolVersion: protocolVersion,
            afterEventID: afterEventID
        )
    }

}

extension LocalAgentServerClient {
    // MARK: - Session lifecycle (issue #1285)

    /// Create a fresh session and return its ID. `metadata` is opaque to
    /// the client and forwarded verbatim — used by the IDE to tag
    /// sessions with `source: "burin-app"` etc.
    public func createSession(
        workspaceID: String? = nil,
        metadata: [String: ACPValue] = [:]
    ) async throws -> String {
        var payload: [String: ACPValue] = [:]
        if let workspaceID, !workspaceID.isEmpty {
            payload["workspace_id"] = .string(workspaceID)
        }
        if !metadata.isEmpty {
            payload["metadata"] = .object(metadata)
        }
        let body = try encoder.encode(ACPValue.object(payload))
        let data = try await sendRaw(method: "POST", path: "/v1/sessions", body: body)
        let value = try decodeJSON(data)
        guard let id = value.objectValue?["id"]?.stringValue else {
            throw LocalAgentServerError.missingField("id")
        }
        return id
    }

    /// Verify a session ID is recognized by the server. Used on IDE
    /// re-launch to confirm the persisted session anchor is still live
    /// before subscribing to its event stream.
    public func attach(sessionID: String) async throws -> LocalAgentSession {
        try await fetchSession(sessionID: sessionID)
    }

    /// Submit a prompt to an existing session. `startTask` is the
    /// spec-friendly name; under the hood it routes through the same
    /// `submitSessionTask` envelope so we have one canonical task-creation
    /// path.
    @discardableResult
    public func startTask(
        sessionID: String,
        prompt: String,
        projectRoot: String? = nil,
        metadata: [String: ACPValue] = [:]
    ) async throws -> LocalAgentTask {
        try await submitSessionTask(
            sessionID: sessionID,
            prompt: prompt,
            projectRoot: projectRoot,
            metadata: metadata
        )
    }

    /// Cooperatively detach from the server. The REST client itself is
    /// stateless, so `disconnect` is currently a documentation surface
    /// for callers (and a future place to flush any client-side telemetry
    /// we add). Crucially, it does NOT instruct the server to close the
    /// session — that's how a 20+ minute agent loop keeps making progress
    /// after IDE quit.
    public func disconnect() async {
        // No-op today; reserved for client-side telemetry flush.
    }

    /// Replay events for a session since a wall-clock instant. Used by
    /// the "re-attach after IDE quit" flow to backfill anything the
    /// client missed while disconnected. For exact-resumption from a
    /// known event boundary, call `listSessionEvents(sessionID:after:)`
    /// directly with an event ID cursor instead.
    public func replay(sessionID: String, since: Date) async throws -> [LocalAgentEvent] {
        let cutoff = Self.replayIsoFormatter.string(from: since)
        let events = try await listSessionEvents(sessionID: sessionID, limit: 500)
        return events.filter { event in
            guard let createdAt = event.createdAt else { return true }
            return createdAt >= cutoff
        }
    }

    nonisolated(unsafe) private static let replayIsoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    // MARK: - HTTP plumbing

    private func getJSON(_ path: String) async throws -> ACPValue {
        let data = try await sendRaw(method: "GET", path: path, body: nil)
        return try decodeJSON(data)
    }

    func requestJSON(method: String, path: String, payload: ACPValue? = nil, privateInput: Bool = false) async throws -> ACPValue {
        let body = try payload.map(encoder.encode)
        let data = try await sendRaw(method: method, path: path, body: body, privateInput: privateInput)
        return try decodeJSON(data)
    }

    private func sendRaw(method: String, path: String, body: Data?, privateInput: Bool = false) async throws -> Data {
        var request = URLRequest(url: endpoint(path))
        if privateInput {
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.httpShouldHandleCookies = false
        }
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
            (data, response) = try await privateInput
                ? httpClient.privateInputData(for: request)
                : httpClient.data(for: request)
        } catch {
            throw LocalAgentServerError.transport(error.localizedDescription)
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            if privateInput { throw HarnVMError.sessionInputTransferFailed }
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

    private static func queryValue(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=?#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    // MARK: - Decoding helpers (resilient to optional/absent fields)

    private static func session(from value: ACPValue) -> LocalAgentSession? {
        guard let object = value.objectValue,
              let id = object["id"]?.stringValue
        else { return nil }
        return LocalAgentSession(
            id: id,
            workspaceID: object["workspace_id"]?.stringValue,
            createdAt: object["created_at"]?.stringValue,
            updatedAt: object["updated_at"]?.stringValue,
            status: object["status"]?.stringValue,
            metadata: object["metadata"],
            raw: value
        )
    }

    private static func event(from value: ACPValue) -> LocalAgentEvent? {
        guard let object = value.objectValue,
              let id = object["id"]?.stringValue
        else { return nil }
        return LocalAgentEvent(
            id: id,
            type: object["type"]?.stringValue ?? object["event"]?.stringValue,
            sessionID: object["session_id"]?.stringValue,
            taskID: object["task_id"]?.stringValue,
            createdAt: object["created_at"]?.stringValue,
            raw: value
        )
    }

    private static func permissionRequest(from value: ACPValue) -> LocalAgentPermissionRequest? {
        guard let object = value.objectValue,
              let id = object["id"]?.stringValue
        else { return nil }
        let summary = object["summary"]?.stringValue
            ?? object["description"]?.stringValue
            ?? object["message"]?.stringValue
        return LocalAgentPermissionRequest(
            id: id,
            sessionID: object["session_id"]?.stringValue,
            toolCallID: object["tool_call_id"]?.stringValue,
            toolName: object["tool_name"]?.stringValue ?? object["tool"]?.stringValue,
            summary: summary,
            status: object["status"]?.stringValue,
            createdAt: object["created_at"]?.stringValue,
            raw: value
        )
    }

    private static func taskFromPossiblyWrappedResponse(_ value: ACPValue) -> LocalAgentTask? {
        if let task = task(from: value) {
            return task
        }
        if let wrapped = value.objectValue?["task"] {
            return task(from: wrapped)
        }
        return nil
    }

    private static func task(from value: ACPValue) -> LocalAgentTask? {
        guard let object = value.objectValue,
              let id = object["id"]?.stringValue
        else { return nil }
        return LocalAgentTask(
            id: id,
            sessionID: object["session_id"]?.stringValue,
            workspaceID: object["workspace_id"]?.stringValue,
            status: object["status"]?.stringValue,
            input: object["input"],
            metadata: object["metadata"],
            createdAt: object["created_at"]?.stringValue,
            updatedAt: object["updated_at"]?.stringValue,
            raw: value
        )
    }
}

// MARK: - Session locator parsing

public struct LocalAgentSessionLocator: Sendable, Equatable {
    public let sessionID: String
    public let serverURL: URL?
    public let apiKey: String?

    public init(sessionID: String, serverURL: URL? = nil, apiKey: String? = nil) {
        self.sessionID = sessionID
        self.serverURL = serverURL
        self.apiKey = apiKey
    }

    /// Parses `burin://session/<id>?server=<url>&token=<token>` (or the
    /// equivalent `burin://attach/session/<id>?...`). Returns `nil` for any
    /// non-session burin:// URL so the caller can fall through to other
    /// handlers (OAuth callback, open-project, etc).
    public init?(url: URL) {
        guard url.scheme?.lowercased() == "burin" else { return nil }
        let host = url.host?.lowercased() ?? ""
        let segments = url.pathComponents.filter { $0 != "/" }
        let sessionID: String?
        switch (host, segments.first) {
        case ("session", _):
            sessionID = segments.last
        case ("attach", "session"):
            sessionID = segments.dropFirst().last
        default:
            return nil
        }
        guard let id = sessionID?.trimmedNonEmpty else { return nil }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let items = components?.queryItems ?? []
        let serverString = items.first(where: { $0.name == "server" || $0.name == "base_url" })?.value
        let token = items.first(where: { $0.name == "token" || $0.name == "api_key" })?.value
        let server = serverString.flatMap { URL(string: $0) }
        self.init(sessionID: id, serverURL: server, apiKey: token?.trimmedNonEmpty)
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
