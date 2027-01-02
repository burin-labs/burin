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
    @Published private(set) var tokenSource: TokenSource = .none
    @Published var focusedSessionID: String?

    /// Where the token comes from when the person types none.
    enum TokenSource: Equatable {
        case none, saved, environment
        /// The key store did not answer, so a saved token may exist.
        case unknown
    }

    let keyGuard: SavedKeyGuard
    private let credentials: BurinCredentialProviding
    private let environmentToken: String?
    private var savedToken = ""
    /// A token a link or a server Burin started put in the field. Nobody typed it.
    private var suppliedToken: String?
    private let externalRuntime = ExternalHarnRuntime()
    private var pollingTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var refreshSeed: UInt64 = 0

    init(
        credentials: BurinCredentialProviding? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let credentials = credentials ?? BurinCredentialClient.shared
        self.credentials = credentials
        keyGuard = SavedKeyGuard(credentials: credentials)
        environmentToken = environment[LocalAgentServerSettings.environmentTokenKey]?.trimmedNonEmpty
        Task { @MainActor [weak self] in await self?.loadSavedToken() }
    }

    func loadSavedToken() async {
        let stored = await credentials.get(LocalAgentServerSettings.credentialKey) ?? ""
        savedToken = stored
        if environmentToken != nil {
            tokenSource = .environment
        } else if credentials.didLastReadTimeOut(for: LocalAgentServerSettings.credentialKey) {
            tokenSource = .unknown
        } else {
            tokenSource = stored.isEmpty ? .none : .saved
            if tokenInput.isEmpty { tokenInput = stored }
        }
    }

    private func supply(token: String) {
        tokenInput = token
        suppliedToken = token.trimmedNonEmpty
    }

    /// The typed token, or the one from the environment.
    private var tokenInUse: String? { tokenInput.trimmedNonEmpty ?? environmentToken }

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
        LocalAgentServerSettings.save(baseURL: baseURLInput)
        connect(reason: .userInitiated)
        Task { await saveTypedToken() }
    }

    /// Saves a token the person typed. An empty field never deletes one.
    func saveTypedToken() async {
        guard let typed = tokenInput.trimmedNonEmpty, typed != savedToken, typed != suppliedToken else { return }
        let account = LocalAgentServerSettings.credentialKey
        guard await SavedKeyGuard.loss(of: account, whenSaving: typed, in: credentials) != .unknown else {
            tokenSource = .unknown
            return
        }
        await keyGuard.save(typed, account: account, name: L10n.LocalAgentAttach.tokenName) { [weak self] in
            guard let self else { return }
            await credentials.set(account, value: typed)
            savedToken = typed
            tokenSource = .saved
        }
    }

    var canRemoveSavedToken: Bool { tokenSource == .saved }

    func removeSavedToken() async {
        await credentials.delete(LocalAgentServerSettings.credentialKey)
        if tokenInput == savedToken { tokenInput = "" }
        savedToken = ""
        tokenSource = .none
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
            supply(token: token)
        }
        if locator.serverURL != nil || locator.apiKey != nil {
            LocalAgentServerSettings.save(baseURL: baseURLInput)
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
        guard let request = LocalAgentConversationAttachRequest(
            sessionID: session.id,
            baseURL: url,
            apiKey: tokenInUse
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
                supply(token: key)
            }
            LocalAgentServerSettings.save(baseURL: baseURLInput)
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
                supply(token: key)
            }
            connect(reason: .focusReturn)
        } catch {
            state = .error(error.localizedDescription)
        }
    }

    private func buildClient() -> LocalAgentServerClient? {
        guard let url = resolvedBaseURL else { return nil }
        return LocalAgentServerClient(
            baseURL: url,
            apiKey: tokenInUse
        )
    }
}

extension LocalAgentAttachManager {
    enum ConnectReason {
        case userInitiated
        case focusReturn
    }
}
