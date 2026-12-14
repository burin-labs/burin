//
//  LocalAgentAttachManager.swift
//  burin
//
//  Observable that drives the native attach window: rebuilds the client
//  when the user changes the base URL or token, polls /v1 + sessions +
//  events + permission-requests on a debounced cadence, and routes
//  permission decisions back through the same client. Polling is
//  intentionally coarse — the canonical realtime path is SSE on a
//  specific task stream, which is what the conversation manager
//  attaches once a session is opened.
//

import Foundation
import BurinCore

@MainActor
final class LocalAgentAttachManager: ObservableObject {
    enum AttachState: Equatable {
        case idle
        case connecting
        case connected
        case error(String)
    }

    @Published private(set) var state: AttachState = .idle
    @Published private(set) var sessions: [LocalAgentSession] = []
    @Published private(set) var events: [LocalAgentEvent] = []
    @Published private(set) var permissionRequests: [LocalAgentPermissionRequest] = []
    @Published private(set) var health: LocalAgentServerHealth?
    @Published private(set) var discovery: LocalAgentServerDiscovery?
    @Published private(set) var lastRefreshAt: Date?
    @Published private(set) var supervisedRuntime: ExternalHarnRuntimeState?
    @Published var baseURLInput: String = LocalAgentServerSettings.baseURLString
    @Published var tokenInput: String = ""
    @Published var focusedSessionID: String?

    private let externalRuntime = ExternalHarnRuntime()
    private var pollingTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var refreshSeed: UInt64 = 0

    init() {
        Task { @MainActor [weak self] in
            let storedToken = await LocalAgentServerSettings.apiToken() ?? ""
            if self?.tokenInput.isEmpty == true {
                self?.tokenInput = storedToken
            }
        }
    }

    deinit {
        pollingTask?.cancel()
        refreshTask?.cancel()
    }

    var resolvedBaseURL: URL? {
        URL(string: baseURLInput.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var connectButtonEnabled: Bool {
        resolvedBaseURL != nil && state != .connecting
    }

    /// Persist the current inputs and re-establish the connection. Safe to
    /// call repeatedly — the manager replaces any in-flight refresh.
    func connectAndPersist() {
        Task { @MainActor in
            await LocalAgentServerSettings.save(baseURL: baseURLInput, token: tokenInput)
            connect(reason: .userInitiated)
        }
    }

    func connect(reason: ConnectReason = .userInitiated) {
        guard let client = buildClient() else {
            state = .error("Enter a valid base URL.")
            return
        }
        if case .connected = state, reason == .focusReturn {
            return
        }
        state = .connecting
        refresh(client: client, force: true)
        restartPolling(client: client)
    }

    func disconnect() {
        pollingTask?.cancel()
        pollingTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        state = .idle
        sessions = []
        events = []
        permissionRequests = []
        health = nil
        discovery = nil
        focusedSessionID = nil
    }

    func adoptLocator(_ locator: LocalAgentSessionLocator) {
        if let serverURL = locator.serverURL {
            baseURLInput = serverURL.absoluteString
        }
        if let token = locator.apiKey {
            tokenInput = token
        }
        if locator.serverURL != nil || locator.apiKey != nil {
            Task { @MainActor in
                await LocalAgentServerSettings.save(baseURL: baseURLInput, token: tokenInput)
            }
        }
        focusedSessionID = locator.sessionID
        connect(reason: .userInitiated)
    }

    func respond(toPermissionRequest requestID: String, approved: Bool, notes: String? = nil) async {
        guard let client = buildClient() else { return }
        do {
            try await client.respondToPermissionRequest(
                requestID: requestID,
                approved: approved,
                notes: notes
            )
            refresh(client: client, force: true)
        } catch {
            state = .error(error.localizedDescription)
        }
    }

    func refreshNow() {
        guard let client = buildClient() else { return }
        refresh(client: client, force: true)
    }

    func attachToConversation(session: LocalAgentSession) {
        guard let url = resolvedBaseURL else {
            state = .error("Enter a valid base URL.")
            return
        }
        focusedSessionID = session.id
        let trimmedToken = tokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let request = LocalAgentConversationAttachRequest(
            sessionID: session.id,
            baseURL: url,
            apiKey: trimmedToken.isEmpty ? nil : trimmedToken
        ) else {
            state = .error("The selected session has no valid ID.")
            return
        }
        NotificationCenter.default.post(
            name: .attachLocalAgentSessionToConversation,
            object: nil,
            userInfo: request.userInfo
        )
    }

    private func restartPolling(client: LocalAgentServerClient) {
        pollingTask?.cancel()
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                // 4 s cadence balances responsiveness with not hammering
                // the local server; a richer SSE attach lives on the
                // task-stream path once a specific session is open.
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if Task.isCancelled { break }
                self?.refresh(client: client, force: false)
            }
        }
    }

    private func refresh(client: LocalAgentServerClient, force: Bool) {
        refreshSeed &+= 1
        let token = refreshSeed
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            await self?.performRefresh(client: client, token: token, force: force)
        }
    }

    private func performRefresh(client: LocalAgentServerClient, token: UInt64, force: Bool) async {
        do {
            let snapshot = try await client.snapshot(limit: 50)
            guard token == refreshSeed else { return }
            health = snapshot.health
            discovery = snapshot.discovery
            sessions = snapshot.sessions
            events = snapshot.events
            permissionRequests = snapshot.permissionRequests
            lastRefreshAt = Date()
            state = .connected
        } catch {
            guard token == refreshSeed else { return }
            if force {
                state = .error(error.localizedDescription)
            }
        }
    }

    /// Ensure a long-lived `harn serve api` is running for the supplied
    /// workspace anchor and re-point the attach inputs at its endpoint.
    /// Idempotent — repeated calls reuse the existing server when its PID
    /// is alive and `/health` responds. The supervised process survives
    /// IDE quit because `ExternalHarnRuntime`'s default launcher
    /// double-forks into a detached subshell.
    func startLocalRuntime(
        workspaceRoot: String,
        pipelinePath: String,
        harnBinaryPath: String,
        apiKey: String? = nil
    ) async {
        state = .connecting
        do {
            let plan = ExternalHarnRuntime.LaunchPlan(
                workspaceRoot: workspaceRoot,
                pipelinePath: pipelinePath,
                harnBinaryPath: harnBinaryPath,
                apiKey: apiKey,
                privacyProfile: try PrivacyProfile.loadValidated()
            )
            let handle = try await externalRuntime.ensureRunning(plan: plan)
            supervisedRuntime = handle.state
            baseURLInput = handle.state.baseURL?.absoluteString ?? baseURLInput
            if let key = handle.state.apiKey {
                tokenInput = key
            }
            await LocalAgentServerSettings.save(baseURL: baseURLInput, token: tokenInput)
            connect(reason: .userInitiated)
        } catch {
            state = .error(error.localizedDescription)
        }
    }

    /// Flag the attach UI when the user clicks "Start local server" but
    /// no workspace can be resolved (no project open, no recent
    /// project). Surfaces a clear message instead of silently no-op'ing.
    func surfaceLocalRuntimeUnavailableHint() {
        state = .error("Open a project before starting the local harn serve runtime.")
    }

    /// Forcibly tear down the supervised external runtime. Only the user
    /// triggers this from the attach UI; never called on IDE quit.
    func stopLocalRuntime() async {
        guard let runtime = supervisedRuntime else { return }
        do {
            try await externalRuntime.shutdown(workspaceRoot: runtime.workspaceRoot)
            supervisedRuntime = nil
            disconnect()
        } catch {
            state = .error(error.localizedDescription)
        }
    }

    /// Look up a previously-supervised runtime for `workspaceRoot` and
    /// re-attach without launching anything new. Called when the attach
    /// window appears so the UI reflects survived state from a prior IDE
    /// launch.
    func rediscoverLocalRuntime(workspaceRoot: String) async {
        do {
            guard let handle = try await externalRuntime.attachIfHealthy(
                workspaceRoot: workspaceRoot, requiring: PrivacyProfile.loadValidated()
            ) else { return }
            supervisedRuntime = handle.state
            baseURLInput = handle.state.baseURL?.absoluteString ?? baseURLInput
            if let key = handle.state.apiKey {
                tokenInput = key
            }
            connect(reason: .focusReturn)
        } catch {
            state = .error(error.localizedDescription)
        }
    }

    private func buildClient() -> LocalAgentServerClient? {
        guard let url = resolvedBaseURL else { return nil }
        let trimmedToken = tokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return LocalAgentServerClient(
            baseURL: url,
            apiKey: trimmedToken.isEmpty ? nil : trimmedToken
        )
    }
}

extension LocalAgentAttachManager {
    enum ConnectReason {
        case userInitiated
        case focusReturn
    }
}
