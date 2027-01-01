//
//  ConversationManager+LocalAgentAttach.swift
//  burin
//
//  Bridges a Harn Agents API session into the existing IDE conversation
//  transcript without launching a second Harn VM owner.
//

import Foundation
import BurinCore

struct LocalAgentConversationAttachRequest: Equatable, Sendable {
    static let sessionIDKey = "sessionID"
    static let baseURLKey = "baseURL"
    static let apiKeyKey = "apiKey"

    let sessionID: String
    let baseURL: URL
    let apiKey: String?

    init?(sessionID: String, baseURL: URL, apiKey: String? = nil) {
        let normalizedSessionID = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedSessionID.isEmpty else { return nil }
        self.sessionID = normalizedSessionID
        self.baseURL = baseURL
        self.apiKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    init?(notification: Notification) {
        guard let sessionID = notification.userInfo?[Self.sessionIDKey] as? String,
              let baseURL = notification.userInfo?[Self.baseURLKey] as? URL
        else {
            return nil
        }
        let apiKey = notification.userInfo?[Self.apiKeyKey] as? String
        self.init(sessionID: sessionID, baseURL: baseURL, apiKey: apiKey)
    }

    var userInfo: [AnyHashable: Any] {
        var values: [AnyHashable: Any] = [
            Self.sessionIDKey: sessionID,
            Self.baseURLKey: baseURL
        ]
        if let apiKey {
            values[Self.apiKeyKey] = apiKey
        }
        return values
    }
}

@MainActor
final class LocalAgentConversationAttachCoordinator {
    static let shared = LocalAgentConversationAttachCoordinator()

    private struct Window {
        weak var conversation: ConversationManager?
        let onAttach: () -> Void
    }
    /// The newest window takes the session; when it closes, the one before does.
    private var windows: [Window] = []
    // `nonisolated(unsafe)`: written only on the main actor; also read in
    // `deinit`, which has exclusive access to the dying instance.
    private nonisolated(unsafe) var observerToken: NSObjectProtocol?

    private init() {
        observerToken = NotificationCenter.default.addObserver(
            forName: .attachLocalAgentSessionToConversation,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let request = LocalAgentConversationAttachRequest(notification: notification) else {
                return
            }
            Task { @MainActor in
                self?.handle(request)
            }
        }
    }

    // Plain (nonisolated) deinit on purpose: an `isolated`-annotated deinit aborts on
    // pre-macOS-26 Swift runtimes when the last release happens in a
    // synchronous context (swiftlang/swift#85663). NotificationCenter
    // observer removal is thread-safe.
    deinit {
        if let observerToken {
            NotificationCenter.default.removeObserver(observerToken)
        }
    }

    func register(conversation: ConversationManager, onAttach: @escaping () -> Void) {
        unregister(conversation)
        windows.append(Window(conversation: conversation, onAttach: onAttach))
    }

    func unregister(_ conversation: ConversationManager) {
        windows.removeAll { $0.conversation == nil || $0.conversation === conversation }
    }

    private func handle(_ request: LocalAgentConversationAttachRequest) {
        guard let window = windows.last, let conversation = window.conversation else { return }
        window.onAttach()
        Task { await conversation.attachLocalAgentSession(request) }
    }
}

extension ConversationManager {
    func attachLocalAgentSession(
        _ request: LocalAgentConversationAttachRequest,
        client: LocalAgentServerClient? = nil
    ) async {
        guard !projectRoot.isEmpty else {
            appendConversationSystemEntry("Open a project before attaching a local agent session.")
            return
        }
        guard activeVMBridge == nil, !isProcessing else {
            appendConversationSystemEntry("Finish or cancel the current run before attaching an external session.")
            return
        }

        if activeLocalAgentSession != nil {
            detachLocalAgentSession()
        }
        let client = client ?? LocalAgentServerClient(baseURL: request.baseURL, apiKey: request.apiKey)
        let handle = ActiveLocalAgentSessionHandle(
            sessionID: request.sessionID,
            baseURL: request.baseURL,
            apiKey: request.apiKey,
            client: client,
            activeTaskID: nil
        )
        activeLocalAgentSession = handle
        sessionInputs.reset()
        runtimeState.inferenceSpeed = nil
        currentACPSessionId = request.sessionID
        prepareTranscriptRestore(sessionID: request.sessionID)
        currentHarnRegistrySessionId = handle.registryID
        guard let hostServer = await prepareLocalAgentAttachRun(request: request, handle: handle) else { return }
        activeLocalAgentHostServer = hostServer
        appendConversationSystemEntry("Attached to local agent session \(shortLocalAgentID(request.sessionID)).")

        activeLocalAgentAttachTask = Task { @MainActor [weak self, client, request, hostServer, registryID = handle.registryID] in
            guard let self else { return }
            do {
                let lastEventID = try await self.replayLocalAgentSession(
                    client: client,
                    sessionID: request.sessionID,
                    hostServer: hostServer
                )
                guard self.activeLocalAgentSession?.registryID == registryID else { return }
                let tasks = try await client.listSessionTasks(sessionID: request.sessionID, limit: 20)
                guard self.activeLocalAgentSession?.registryID == registryID else { return }
                if let running = tasks.last(where: { !$0.isTerminal }) {
                    self.activeLocalAgentSession?.activeTaskID = running.id
                    self.monitorLocalAgentTask(taskID: running.id, client: client)
                }
                let stream = hostServer.attachManagedTaskStream(
                    configuration: client.sessionEventStreamConfiguration(
                        sessionID: request.sessionID,
                        afterEventID: lastEventID
                    )
                )
                self.activeLocalAgentStream = stream
            } catch {
                guard self.activeLocalAgentSession?.registryID == registryID else { return }
                let reason = "Failed to attach local agent session: \(error.localizedDescription)"
                self.appendConversationSystemEntry(reason, level: .error)
                self.detachLocalAgentSession(failureReason: reason)
            }
        }
    }

    func sendMessageToAttachedLocalAgent(_ text: String, displayText: String? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let handle = activeLocalAgentSession else {
            pendingDisplayText = displayText
            executeMessage(trimmed)
            return
        }
        if let activeTaskID = handle.activeTaskID {
            appendConversationSystemEntry(
                "Attached session task \(shortLocalAgentID(activeTaskID)) is still running. Cancel it before sending another prompt."
            )
            return
        }

        Task { @MainActor [weak self] in
            guard let self, self.activeLocalAgentSession?.registryID == handle.registryID else { return }
            do {
                try await ExternalHarnRuntime().requireInferenceAdmission(
                    workspaceRoot: self.projectRoot,
                    endpoint: handle.client.baseURL,
                    privacyProfile: PrivacyProfile.loadValidated()
                )
            } catch {
                guard self.activeLocalAgentSession?.registryID == handle.registryID else { return }
                self.appendConversationSystemEntry(error.localizedDescription)
                return
            }
            guard self.activeLocalAgentSession?.registryID == handle.registryID else { return }
            let hookResponse = await HooksService.shared.executeHook(
                HookExecutionRequest(
                    event: .userPromptSubmit,
                    payload: self.userPromptHookPayload(text: trimmed)
                )
            )
            guard self.activeLocalAgentSession?.registryID == handle.registryID else { return }
            if let blocked = hookResponse.blockedMessage {
                self.appendConversationSystemEntry("[Hook blocked] \(blocked)")
                return
            }
            for warning in hookResponse.warnings {
                self.appendConversationSystemEntry("Hook warning: \(warning)")
            }
            do {
                try await handle.client.synchronizeSessionInputs(self.sessionInputs.storage, sessionID: handle.sessionID)
                guard self.activeLocalAgentSession?.registryID == handle.registryID else { return }
                let messageText = self.buildMessageText(trimmed)
                self.appendLocalAgentUserEntry(trimmed, historyText: messageText, displayText: displayText)
                let task = try await handle.client.submitSessionTask(
                    sessionID: handle.sessionID,
                    prompt: messageText,
                    projectRoot: self.projectRoot,
                    metadata: [
                        "attached_acp_session_id": .string(handle.sessionID)
                    ]
                )
                guard self.activeLocalAgentSession?.registryID == handle.registryID else { return }
                self.activeLocalAgentSession?.activeTaskID = task.id
                // Clear previous turn's sitrep card; attached agent starts fresh.
                self.sitrepCard = nil
                PendingEditsManager.shared.beginReviewTurn()
                self.isProcessing = true
                self.isCancelling = false
                self.monitorLocalAgentTask(taskID: task.id, client: handle.client)
            } catch {
                guard self.activeLocalAgentSession?.registryID == handle.registryID else { return }
                self.appendConversationSystemEntry("Failed to send prompt to attached session: \(error.localizedDescription)", level: .error)
                self.isProcessing = false
                self.isCancelling = false
            }
        }
    }

    func detachLocalAgentSession(clearTranscriptState: Bool = true, failureReason: String? = nil) {
        sessionInputs.reset()
        let registryID = activeLocalAgentSession?.registryID
        activeLocalAgentAttachTask?.cancel()
        activeLocalAgentAttachTask = nil
        activeLocalAgentTaskMonitor?.cancel()
        activeLocalAgentStream?.cancel()
        activeLocalAgentTaskMonitor = nil
        activeLocalAgentStream = nil
        activeLocalAgentSession = nil
        activeLocalAgentHostServer = nil
        if let registryID {
            HarnSessionRegistry.shared.updateState(
                id: registryID, state: failureReason == nil ? .finished : .failed, failureReason: failureReason
            )
        }
        if clearTranscriptState {
            currentACPSessionId = nil
            currentHarnRegistrySessionId = nil
        }
        isProcessing = false
        isCancelling = false
    }

    private func prepareLocalAgentAttachRun(
        request: LocalAgentConversationAttachRequest,
        handle: ActiveLocalAgentSessionHandle
    ) async -> HarnHostServer? {
        let registryID = handle.registryID
        HarnSessionRegistry.shared.register(HarnSessionEntry(
            id: registryID,
            kind: .agentLoop,
            label: L10n.AgentSessions.attachedTitle(shortLocalAgentID(request.sessionID)),
            projectRoot: projectRoot,
            pipelinePath: "harn-agents://\(handle.client.baseURL.host ?? "local")/sessions/\(request.sessionID)",
            task: "Attach to local agent session \(request.sessionID)",
            model: provider?.modelId,
            provider: "harn-local",
            state: .starting,
            parentId: nil,
            branchedAtEventIndex: nil
        ))
        let env = IDEAgentEnvironment(
            from: self,
            maintenanceEnvironment: await HarnLLMEnvironment.build()
        )
        guard activeLocalAgentSession?.registryID == registryID else { return nil }
        let delegate = IDEAgentDelegate(manager: self)
        let bridge = HarnPipelineBridge(
            agentDelegate: delegate,
            startTime: Date(),
            workspaceAnchorProjectRoot: projectRoot
        )
        delegate.pipelineBridge = bridge
        bridge.onTraceUpdate = { [weak self] trace in
            DispatchQueue.main.async {
                guard let self, self.activeLocalAgentSession?.registryID == registryID else { return }
                self.pipelineTrace = trace
                self.taskState.refreshLive(trace: trace, runRecordPath: nil, projectRoot: self.projectRoot)
            }
        }

        let context = AgentContext(
            projectRoot: projectRoot,
            task: "Attach to local agent session \(request.sessionID)",
            config: AgentPipelineConfig(
                selectedModelId: provider?.modelId ?? "",
                selectedProvider: provider?.harnProviderName ?? "",
                conversationLanguage: ConversationLanguagePreference.load()
            )
        )
        context.scanResult = RepoScanner.shared.scanResult
        _ = configureSessionInputs(on: context)
        context.directoryMetadata = await DirectoryMetadataSnapshotLoader.load(projectRoot: projectRoot)
        guard activeLocalAgentSession?.registryID == registryID else { return nil }
        recordContextReadiness(on: bridge, context: context, projectRoot: projectRoot)
        bridge.pipelineDidStart(name: "Local agent attach")
        bridge.pipelineDidStartPhase(
            "local_agent_attach",
            metadata: [
                "session_id": request.sessionID,
                "base_url": request.baseURL.absoluteString
            ]
        )

        HarnSessionRegistry.shared.updateState(id: registryID, state: .running)

        let hostServer = HarnHostServer(
            context: context,
            environment: env,
            delegate: delegate,
            pipelineBridge: bridge,
            librarianRegistryFactory: { await LibrarianRegistryBuilder.makeAppRegistry() },
            protectedProfileReauthenticator: { reason in
                await ProtectedProfileReauthenticator.authenticate(reason: reason)
            }
        )
        hostServer.harnSessionId = registryID
        hostServer.hookSessionID = request.sessionID
        hostServer.transcriptStore = transcriptStore
        return hostServer
    }

    private func replayLocalAgentSession(
        client: LocalAgentServerClient,
        sessionID: String,
        hostServer: HarnHostServer
    ) async throws -> String? {
        let events = try await client.listSessionEvents(sessionID: sessionID, limit: 200)
        guard activeLocalAgentSession?.registryID == hostServer.harnSessionId else { return nil }
        for event in events {
            routeLocalAgentEvent(event, to: hostServer)
        }
        hostServer.flushPendingAssistantTranscript()
        return events.last?.id
    }

    private func routeLocalAgentEvent(_ event: LocalAgentEvent, to hostServer: HarnHostServer) {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(event.raw),
              let text = String(data: data, encoding: .utf8)
        else {
            return
        }
        let translated = HarnAgentsEventTranslator().translate(HarnAgentsSSEEvent(
            id: event.id,
            event: event.type,
            data: text
        ))
        guard let notification = translated.notification else { return }
        hostServer.handleNotification(method: notification.method, params: notification.params)
    }

    private func monitorLocalAgentTask(taskID: String, client: LocalAgentServerClient) {
        guard let registryID = activeLocalAgentSession?.registryID else { return }
        activeLocalAgentTaskMonitor?.cancel()
        activeLocalAgentTaskMonitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled { break }
                guard let task = try? await client.fetchTask(taskID: taskID) else { continue }
                guard task.isTerminal else { continue }
                await MainActor.run {
                    guard let self,
                          self.activeLocalAgentSession?.registryID == registryID,
                          self.activeLocalAgentSession?.activeTaskID == taskID
                    else { return }
                    self.activeLocalAgentSession?.activeTaskID = nil
                    self.isProcessing = false
                    self.isCancelling = false
                }
                break
            }
        }
    }

    private func appendLocalAgentUserEntry(_ text: String, historyText: String, displayText: String? = nil) {
        var userEntry = ChatEntry(kind: .userMessage, text: text)
        userEntry.origin = .ideUser
        userEntry.stream = .conversation
        userEntry.displayText = displayText
        tree.append(entry: userEntry, parentId: nil)
        appendConversationLogEntry(userEntry)
        appendMessageToHistory(historyText)
        if let currentHarnRegistrySessionId {
            HarnSessionRegistry.shared.appendTranscript(
                id: currentHarnRegistrySessionId,
                message: ["role": "user", "content": historyText]
            )
        }
    }

    private func appendConversationSystemEntry(_ text: String, level: TranscriptNoticeLevel = .info) {
        let entry = ChatEntry.turnOutcomeNotice(text, level: level)
        tree.append(entry: entry, parentId: nil)
        appendConversationLogEntry(entry)
    }

    private func shortLocalAgentID(_ value: String) -> String {
        value.count > 12 ? "\(value.prefix(12))..." : value
    }
}

extension Notification.Name {
    static let attachLocalAgentSessionToConversation = Notification.Name("burin.attachLocalAgentSessionToConversation")
}
