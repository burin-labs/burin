import Foundation
import os
import BurinCore
import LSPClient

private let agentLog = BurinLogger(subsystem: "com.burin.code", category: "AgentLoop")

extension ConversationManager {
    private func localAgentSessionStart() -> HarnSessionStart {
        if let fork = pendingSideChatFork { return .fork(fork) }
        if let representedSessionID { return .resume(representedSessionID) }
        return .new
    }

    private enum AgentLoopAttemptOutcome {
        case completed(summary: String, lastAssistantMessage: String, transcriptPath: String)
        case cancelled
        case failed(HarnTurnFailure)
    }

    // MARK: - Agent loop entry point

    // `prompt` is the model-facing text for a fresh user turn; nil re-sends
    // the last user bubble, as plan mode does.
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func runAgentLoop(preSessionReminders: [ReminderSpec] = [], prompt: String? = nil, userEntryID: UUID? = nil) async {
        let ownerRoot = projectRoot
        let ownerDraft = draftConversationID
        let ownerGeneration = executionGeneration
        @MainActor func ownsTurn(requiresOriginalRoot: Bool = true) -> Bool {
            !Task.isCancelled && ownerDraft == draftConversationID && ownerGeneration == executionGeneration
                && (!requiresOriginalRoot || ownerRoot == projectRoot)
        }
        // Freeze the admitted row before model preparation or any other await.
        let userEntry = userEntryID.flatMap { tree.nodes[$0]?.entry }
            ?? entries.last(where: { $0.kind == .userMessage })
        let task = userEntry?.text ?? ""
        if currentAcceptedAssistantTurn == nil {
            acceptAssistantTurn(task: task)
        }
        let userContent = userEntry?.userTurnContent
        var promptMessageId = userEntry?.id.uuidString
        var sessionStart = localAgentSessionStart()
        let candidateContext = usesChatHistorySessionGoal ? ChatHistoryService.shared.activeBindingContext() : nil
        let historyContext = candidateContext?.projectRoot == ownerRoot ? candidateContext : nil
        let modelRegistry = ModelRegistry.shared
        let resolvedModel = await modelRegistry.beginTurnResolution()
        guard ownsTurn() else { return }
        guard resolvedModel else {
            if let refusal = modelRegistry.selectionRefusal {
                tree.append(entry: .turnOutcomeNotice(refusal.message, level: .error), parentId: nil)
            } else if !Task.isCancelled, modelRegistry.catalogSelectionError != nil {
                tree.append(entry: .turnOutcomeNotice(SettingsL10n.Models.modelsUnavailable, level: .error), parentId: nil)
            }
            isProcessing = false
            isCancelling = false
            agentProgress = nil
            return
        }
        updateProviderInfo()
        guard var provider = provider else { return }

        pipelineTrace = nil
        pipelineDidSetResult = false
        pipelineResultText = nil

        let loopStartTime = Date()
        agentProgress = AgentProgress(
            currentStep: 0,
            description: HarnHostServer.turnRunningDescription,
            startTime: loopStartTime
        )

        let personaInvocation = pendingPersonaInvocation
        let runProjectRoot = personaInvocation?.scopeRoot ?? projectRoot
        let executionPlan = TestbenchRunSettingsStore.shared.executionPlan(
            projectRoot: runProjectRoot
        )
        runtimeState.activeTestbenchExecutionPlan = executionPlan
        let modelSource = executionPlan.modelSource
        let providerGate = ProviderTurnGate(
            modelSource: modelSource,
            live: .init(
                prepareLocalModel: { [self] startTime in
                    await prepareLocalModel(startTime: startTime)
                },
                observeOllama: ollamaPreflightClient.observe,
                preflightProvider: { [self] route, observed in
                    await preflightProviderError(route: route, observed: observed)
                }
            )
        )

        // Resolve the effective local model before threading it into the turn:
        // prefer qwen3.6 on llama.cpp (starting the server only when opted in) and
        // degrade to the zero-setup Ollama default when it is unavailable.
        // Fixture-backed runs exercise Harn without consuming a live model, so
        // starting a model server for them is both waste and a competing gate.
        await providerGate.prepareLocalModel(startTime: loopStartTime)
        guard ownsTurn() else { return }
        provider = self.provider ?? provider

        // Select pipeline based on mode
        let pipelineName = resolvedPipelineName()
        agentLog.info("[AgentLoop] Using Harn pipeline '\(pipelineName)'")

        let executionToolExecutor = toolExecutor
        let originalPathRestrictionRoot = executionToolExecutor?.pathRestrictionRoot
        if let personaInvocation, let toolExecutor {
            toolExecutor.pathRestrictionRoot = personaInvocation.scopeRoot
        }
        defer {
            executionToolExecutor?.pathRestrictionRoot = originalPathRestrictionRoot
        }

        // The IDE does not pin an escalation target; eval and headless lanes
        // do. This value feeds both the pipeline config below and the arming
        // check here, because Harn's ladder reads the same field
        // (feature-flags.harn::escalation_target_configured).
        let smartModelID: String? = nil
        // Declaring escalation candidates stages one keychain item per
        // credential the machine holds. Only an armed ladder can use them, so
        // only an armed ladder pays for them (bc#6609).
        let escalationArmed = SmartEscalationArming.isArmed(smartModelID: smartModelID)
        let modelRoute = await HarnLLMEnvironment.resolve(
            providerName: provider.harnProviderName,
            modelName: provider.modelId,
            includeEscalationCandidates: escalationArmed,
            modelSource: modelSource,
            projectRoot: ownerRoot
        )
        guard ownsTurn() else { return }

        // Build environment and delegate. The environment reuses the
        // resolution above rather than making its own: a second resolution
        // restages the same credentials, and staging blocks on the keychain.
        let env = IDEAgentEnvironment(
            from: self,
            projectRootOverride: runProjectRoot,
            maintenanceEnvironment: modelRoute.environment
        )
        let delegate = IDEAgentDelegate(manager: self, historyContext: historyContext)

        let conversationLanguage = ConversationLanguagePreference.load()
        // The cheap->smart verification-escalation target is no longer computed
        // host-side: Harn derives it in-pipeline (lib/runtime/smart-escalation.harn)
        // when the ladder is armed (BURIN_SMART_ESCALATION or
        // agent.stop_policy=escalate_single). The smart* config fields remain an
        // explicit-override passthrough only.
        let securityMode = Self.resolvedSecurityMode()
        // Resolve against the conversation project root (same inventory Settings
        // installs into), not persona scopeRoot, so UI and execution share one
        // effective-model projection.
        let securityGuardModel = await Self.resolvedSecurityGuardModel(
            securityMode: securityMode,
            projectRoot: projectRoot
        )
        guard ownsTurn() else { return }
        var llmEnvironment = modelRoute.environment
        let runtimeProvider = modelRoute.route.runtimeProvider
        let config = AgentPipelineConfig(
            selectedModelId: provider.modelId,
            selectedProvider: runtimeProvider,
            smartModelId: smartModelID,
            enableReflection: false,
            approvalMode: ApprovalMode.current.permissionApprovalMode,
            approvalResolver: ApprovalMode.current.approvalResolver,
            securityMode: securityMode,
            securityGuardModel: securityGuardModel,
            conversationLanguage: conversationLanguage
        )
        let context = AgentContext(
            projectRoot: runProjectRoot,
            task: task,
            config: config
        )
        await wireContext(context, env: env)
        guard ownsTurn() else { return }

        // Stage markers between pipeline selection and the first VM byte.
        //
        // Every early exit below reports itself, so a turn that stops here is
        // visible. A turn that *suspends* here is not: it holds no thread, emits
        // nothing, and leaves a post-mortem indistinguishable from a turn that
        // never started (bc#6931). These name the last boundary that was
        // crossed, which is the only way to tell those apart after the fact.
        agentLog.info("[AgentLoop] stage=readiness-gate")

        let preflightError = await providerGate.preflightProvider(
            route: modelRoute.route, environment: modelRoute.environment
        ) { observed in
            guard ownsTurn() else { return "" }
            let blocked = await BurinSessionReadiness.shared.blockingMessage(
                projectRoot: ownerRoot, modelSource: modelSource, resolvedModelRoute: modelRoute.route,
                localObservation: observed
            )
            guard ownsTurn() else { return "" }
            if blocked == nil { agentLog.info("[AgentLoop] stage=provider-preflight") }
            return blocked
        }
        guard ownsTurn() else { return }
        if let error = preflightError {
            delegate.agentDidFail(error: error)
            agentProgress = nil
            return
        }

        let vmConfig = buildVMConfig(
            maxDuration: config.maxDurationSeconds,
            projectRoot: runProjectRoot,
            llmEnvironment: &llmEnvironment,
            executionPlan: executionPlan
        )
        // Resolve the runtime and its ACP spelling together. Burin's own
        // runtime wins here, because `harn serve acp` takes no confinement
        // input at all and left the IDE as the one surface that selected no
        // sandbox profile (bc#8381).
        guard let runtimeLauncher = HarnVMBridge.findRuntimeLauncher(
            config: vmConfig,
            preferGuardNeural: config.shouldPreferGuardNeuralRuntime()
        ) else {
            // Same condition the bridge reports mid-turn, so it says the same
            // thing: one translator, not a preflight sentence that names a
            // script only a source checkout has (#6669).
            delegate.agentDidFail(error: HarnPromptFailureNotice.runtimeMissingMessage)
            agentProgress = nil
            return
        }

        let resolvedPipeline = resolveAgentPipelinePath(
            pipelineName: pipelineName,
            personaInvocation: personaInvocation,
            projectRoot: projectRoot,
            vmConfig: vmConfig
        )
        let pipelinePath: String
        switch resolvedPipeline {
        case .success(let resolved):
            pipelinePath = resolved
        case .failure(let error):
            // The resolver's own wording goes to the log, not the chat.
            if let diagnostic = error.diagnostic {
                agentLog.error("pipeline resolution failed: \(diagnostic)")
            }
            delegate.agentDidFail(error: error.localizedDescription)
            agentProgress = nil
            return
        }

        let hookSessionID = representedSessionID ?? ownerDraft.uuidString
        agentLog.info("[AgentLoop] stage=session-start-hook")
        let sessionStartResponse = await HooksService.shared.executeHook(
            HookExecutionRequest(
                event: .sessionStart,
                payload: sessionStartHookPayload(
                    task: task,
                    model: provider.modelId,
                    sessionID: hookSessionID
                )
            )
        )
        guard ownsTurn() else { return }
        if let blocked = sessionStartResponse.blockedMessage {
            appendHookActivity(text: "[Hook blocked] \(blocked)")
            agentProgress = nil
            return
        }

        var pendingTask = task
        agentLog.info("[AgentLoop] stage=context-digest")
        let contextDigestReminders = await ContextDigestReminderBuilder.budgetedReminders(
            projectRoot: runProjectRoot,
            extraEnvironment: config.extraEnvironment,
            scanResult: RepoScanner.shared.scanResult
        )
        guard ownsTurn() else { return }
        // Host-originated ambient context flows into the VM via
        // `session/remind`, so hooks and context digests land as
        // lifecycle reminders instead of being concatenated into the
        // user's first turn.
        var pendingReminders: [ReminderSpec] = preSessionReminders
            + sessionStartResponse.reminders
            + contextDigestReminders
        var promptContentForNextAttempt = userContent?.promptContent ?? initialPromptContent(
            for: pendingTask,
            prompt: prompt,
            imageBlocks: []
        )
        var stopHookActive = false
        var sessionOutcome = "failed"
        var finalAssistantMessage = ""
        var finalTranscriptPath = currentRunRecordPath ?? ""

        env.agentRunDidStart()
        defer { env.agentRunDidFinish() }

        let maxStopHookRetries = 3
        attemptLoop: for attempt in 0..<maxStopHookRetries {
            agentLog.info("[AgentLoop] stage=vm-attempt attempt=\(attempt)")
            let runtimeLease: HarnWorkspaceRuntime.Lease
            do {
                runtimeLease = try await workspaceRuntime.acquire(
                    launcher: runtimeLauncher, config: vmConfig, pipelinePath: pipelinePath,
                    projectRoot: env.projectRoot, mode: executionChatMode.rawValue.lowercased()
                )
            } catch {
                if ownsTurn(requiresOriginalRoot: false) { delegate.agentDidFail(error: error.localizedDescription) }
                return
            }
            guard ownsTurn(requiresOriginalRoot: false) else {
                workspaceRuntime.release(runtimeLease)
                return
            }
            let attemptOutcome = await runAgentLoopAttempt(
                task: pendingTask,
                pipelinePath: pipelinePath,
                runtimeLease: runtimeLease,
                config: vmConfig,
                context: context,
                env: env,
                delegate: delegate,
                loopStartTime: loopStartTime,
                hookSessionID: hookSessionID,
                stopHookActive: stopHookActive,
                promptContent: promptContentForNextAttempt,
                promptMessageId: promptMessageId,
                sessionStart: sessionStart,
                preSessionReminders: pendingReminders
            )
            workspaceRuntime.release(runtimeLease)
            guard ownsTurn(requiresOriginalRoot: false) else { return }
            promptContentForNextAttempt = nil
            promptMessageId = nil
            if let representedSessionID { sessionStart = .resume(representedSessionID) }
            pendingReminders = []

            switch attemptOutcome {
            case .completed(let summary, let lastAssistantMessage, let transcriptPath):
                finalAssistantMessage = lastAssistantMessage
                finalTranscriptPath = transcriptPath

                let stopResponse = await HooksService.shared.executeHook(
                    HookExecutionRequest(
                        event: .stop,
                        payload: stopHookPayload(
                            lastAssistantMessage: lastAssistantMessage,
                            model: provider.modelId,
                            sessionID: hookSessionID,
                            transcriptPath: transcriptPath,
                            stopHookActive: stopHookActive
                        )
                    )
                )
                guard ownsTurn(requiresOriginalRoot: false) else { return }

                if let blocked = stopResponse.blockedMessage {
                    if attempt + 1 >= maxStopHookRetries {
                        let message = "Stop hook kept blocking completion: \(blocked)"
                        appendHookActivity(text: message)
                        delegate.agentDidFail(error: message)
                        sessionOutcome = "failed"
                        break attemptLoop
                    }

                    appendHookActivity(text: "Stop hook requested continuation: \(blocked)")
                    appendMessageToHistory(blocked)
                    pendingTask = blocked
                    // Hook reminders flow into the next attempt's VM start
                    // via `session/remind`; the blocked message is the new
                    // user-turn body so the agent has visible direction
                    // without mutating hook feedback into the user turn.
                    pendingReminders = stopResponse.reminders
                    stopHookActive = true
                    continue
                }

                for warning in stopResponse.warnings {
                    appendHookActivity(text: "Hook warning: \(warning)")
                }

                sessionOutcome = "completed"
                delegate.agentDidComplete(summary: summary)
                break attemptLoop

            case .cancelled:
                sessionOutcome = "cancelled"
                delegate.agentDidCancel()
                break attemptLoop

            case .failed(let error):
                sessionOutcome = "failed"
                delegate.agentDidFail(error)
                break attemptLoop
            }
        }

        activeVMBridge = nil
        currentACPSessionId = nil
        currentHarnRegistrySessionId = nil
        agentLog.info("[AgentLoop] Harn pipeline '\(pipelineName)' completed")
        agentProgress = nil
        pendingPersonaInvocation = nil
        updateContextUsage()

        finalizeAgentRun()

        let sessionEndResponse = await HooksService.shared.executeHook(
            HookExecutionRequest(
                event: .sessionEnd,
                payload: sessionEndHookPayload(
                    outcome: sessionOutcome,
                    model: provider.modelId,
                    sessionID: hookSessionID,
                    transcriptPath: finalTranscriptPath,
                    lastAssistantMessage: finalAssistantMessage
                )
            )
        )
        guard ownsTurn(requiresOriginalRoot: false) else { return }
        if let blocked = sessionEndResponse.blockedMessage {
            appendHookActivity(text: "SessionEnd hook reported block: \(blocked)")
        }
        for warning in sessionEndResponse.warnings {
            appendHookActivity(text: "Hook warning: \(warning)")
        }
    }

    // swiftlint:disable:next function_body_length function_parameter_count
    private func runAgentLoopAttempt(
        task: String,
        pipelinePath: String,
        runtimeLease: HarnWorkspaceRuntime.Lease,
        config: HarnVMConfig,
        context: AgentContext,
        env: IDEAgentEnvironment,
        delegate: IDEAgentDelegate,
        loopStartTime: Date,
        hookSessionID: String,
        stopHookActive: Bool,
        promptContent: [HarnValue]?,
        promptMessageId: String?,
        sessionStart: HarnSessionStart,
        preSessionReminders: [ReminderSpec] = []
    ) async -> AgentLoopAttemptOutcome {
        let generation = UUID()
        let usageConversationID = draftConversationID
        activeVMGeneration = generation
        defer {
            if activeVMGeneration == generation { activeVMGeneration = nil }
        }
        let bridge = HarnPipelineBridge(
            agentDelegate: delegate,
            startTime: loopStartTime,
            workspaceAnchorProjectRoot: env.projectRoot
        )
        delegate.pipelineBridge = bridge
        bridge.onTraceUpdate = { [weak self] trace in
            DispatchQueue.main.async {
                guard let self, self.activeVMGeneration == generation else { return }
                self.pipelineTrace = trace
                let runRecordPath = trace.runRecord?.absolutePath ?? trace.runRecord?.path ?? self.currentRunRecordPath
                self.taskState.refreshLive(
                    trace: trace,
                    runRecordPath: runRecordPath,
                    projectRoot: self.projectRoot
                )
            }
        }
        recordContextReadiness(on: bridge, context: context, environment: env)

        let turn = runtimeLease.turn
        let vmBridge = turn.bridge
        let usageLoader = Self.usageProjectionLoader(config: config)
        let usageSettlement = HarnInvocationUsage(projectRoot: env.projectRoot, loader: usageLoader)
        activeVMBridge = vmBridge
        defer {
            if activeVMBridge === vmBridge {
                activeVMBridge = nil
                currentACPSessionId = nil
                currentHarnRegistrySessionId = nil
            }
        }
        let harnSessionId = UUID()
        currentHarnRegistrySessionId = harnSessionId
        let sessionLabel = HarnSessionEntry.title(forTask: task, fallback: L10n.AgentSessions.untitledChat)
        HarnSessionRegistry.shared.register(HarnSessionEntry(
            id: harnSessionId,
            kind: .agentLoop,
            label: sessionLabel,
            // Notifications open the conversation workspace, not a persona execution scope.
            projectRoot: projectRoot,
            pipelinePath: pipelinePath,
            task: task,
            model: context.config?.selectedModelId,
            provider: context.config?.selectedProvider,
            state: .running,
            parentId: pendingSideChatParentRegistryId,
            branchedAtEventIndex: pendingSideChatForkEventIndex
        ))
        if !task.isEmpty {
            HarnSessionRegistry.shared.appendTranscript(
                id: harnSessionId,
                message: ["role": "user", "content": task]
            )
        }
        let inputStorage = configureSessionInputs(on: context)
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
        hostServer.harnSessionId = harnSessionId
        hostServer.hookSessionID = hookSessionID
        hostServer.hookTranscriptPath = currentRunRecordPath ?? ""
        hostServer.stopHookActive = stopHookActive
        hostServer.transcriptStore = transcriptStore
        runtimeState.activeTranscriptHost = hostServer
        defer {
            hostServer.settleStoppedTranscriptCalls()
            runtimeState.clearTranscriptHost(ifCurrent: hostServer)
        }
        wireAgentLoopHostEvents(hostServer, vmBridge: vmBridge, environment: env, generation: generation)

        do {
            // Carry the selected mode verbatim. The profile registry decides
            // whether it has a mode-specific default; the IDE invents no mapping.
            let receipt = try await turn.run(.init(
                pipelinePath: pipelinePath,
                task: task,
                projectRoot: env.projectRoot,
                promptContent: promptContent,
                promptMessageId: promptMessageId,
                sessionStart: sessionStart,
                preSessionReminders: preSessionReminders,
                agentMode: executionChatMode.rawValue.lowercased(),
                includeCanonicalRecap: Self.hasNotebookIntent(promptContent),
                sessionInputs: inputStorage,
                usageSettlement: usageSettlement,
                onPromptDispatched: { [weak self, weak vmBridge] in
                    Task { @MainActor in
                        guard let self, let vmBridge, self.activeVMGeneration == generation else { return }
                        self.installMonitorDelivery(using: vmBridge)
                        self.markLocalExecutionReady(using: vmBridge)
                    }
                },
                onPromptFinished: { [weak self] in
                    guard self?.activeVMGeneration == generation else { return }
                    self?.closeSteeringWindowIfCurrent(vmBridge)
                },
                onStoppedTurn: {
                    Self.markAgentLoopStopped(harnSessionId)
                }
            ))
            releaseRuntimeAndSettleUsage(
                runtimeLease, usage: usageSettlement, generation: generation, conversationID: usageConversationID
            )
            guard isCurrentAgentLoopAttempt(generation) else {
                Self.markAgentLoopStopped(harnSessionId)
                return .cancelled
            }
            currentACPSessionId = vmBridge.sessionId
            representedSessionID = vmBridge.sessionId
            publishNotebookRecap(receipt.canonicalRecap?.snapshot)
            pendingSideChatFork = nil
            pendingSideChatParentRegistryId = nil
            pendingSideChatForkEventIndex = nil
            let terminalOutcome = receipt.terminal
            let exitCode = receipt.exitCode
            refreshTaskState(from: bridge)
            hostServer.flushPendingAssistantTranscript()
            let persistedRunPath = attachRunRecordFromTrace(bridge.trace, registryID: harnSessionId)

            // A natural terminal says the loop ended on its own. The completion
            // gate's receipt says whether the work was accepted, and headless
            // and the TUI read that same receipt, so a refused turn is not
            // finished here either.
            // A run ended only because nothing could check its work is done, with a caveat.
            let naturalEnd = HarnNaturalTurnEnd(terminal: terminalOutcome, receipt: hostServer.latestCompletionReceipt)
            if HarnNaturalTurnEnd.finishedWork(terminalOutcome) {
                monitorIdleTurnSettled(completed: true)
                reportNaturalTurnWarning(naturalEnd, delegate: delegate)
                let transcriptPath = persistedRunPath ?? currentRunRecordPath ?? ""
                if let persistedRunPath, !persistedRunPath.isEmpty {
                    let inspector = HarnSessionInspector.shared
                    let restoredHistory = await inspector.restoreMessageHistory(
                        path: persistedRunPath,
                        projectRoot: env.projectRoot
                    ) ?? []
                    guard isCurrentAgentLoopAttempt(generation) else { return .cancelled }
                    restoreMessageHistory(restoredHistory)
                }
                surfaceFinalResponseIfNeeded(from: bridge.trace, delegate: delegate)
                if case .notFinished(let message) = naturalEnd {
                    HarnSessionRegistry.shared.updateState(id: harnSessionId, state: .failed, failureReason: message)
                    return .failed(HarnTurnFailure(message: message))
                }
                HarnSessionRegistry.shared.updateState(id: harnSessionId, state: .finished)
                return .completed(
                    summary: bridge.summary(),
                    lastAssistantMessage: latestAssistantHookMessage(),
                    transcriptPath: transcriptPath
                )
            }

            // Harn's typed terminal owns "a person stopped this", including a
            // stop another client sent, which this host's own flags never see.
            if terminalOutcome?.kind == .userCancelled || isCancelling || Task.isCancelled {
                Self.markAgentLoopStopped(harnSessionId)
                return .cancelled
            }
            let failure = terminalOutcome.map {
                HarnPromptFailureNotice.failure(
                    for: $0,
                    lastProviderError: bridge.trace.lastProviderFailureMessage,
                    keyRejection: bridge.trace.lastKeyRejection
                )
            } ?? HarnTurnFailure(message: pipelineFailureMessage(for: vmBridge, exitCode: exitCode))
            HarnSessionRegistry.shared.updateState(id: harnSessionId, state: .failed, failureReason: failure.message)
            return .failed(failure)
        } catch {
            releaseRuntimeAndSettleUsage(
                runtimeLease, usage: usageSettlement, generation: generation, conversationID: usageConversationID
            )
            guard isCurrentAgentLoopAttempt(generation) else {
                Self.markAgentLoopStopped(harnSessionId)
                return .cancelled
            }
            closeSteeringWindowIfCurrent(vmBridge)
            refreshTaskState(from: bridge)
            _ = attachRunRecordFromTrace(bridge.trace, registryID: harnSessionId)
            pendingSideChatFork = nil
            pendingSideChatParentRegistryId = nil
            pendingSideChatForkEventIndex = nil
            if isCancelling || Task.isCancelled {
                Self.markAgentLoopStopped(harnSessionId)
                return .cancelled
            }
            let failure = agentLoopFailure(for: error, vmBridge: vmBridge)
            HarnSessionRegistry.shared.updateState(id: harnSessionId, state: .failed, failureReason: failure.message)
            return .failed(failure)
        }
    }

    private static func markAgentLoopStopped(_ id: UUID) {
        guard HarnSessionRegistry.shared.entry(id: id)?.state != .stopped else { return }
        HarnSessionRegistry.shared.updateState(id: id, state: .stopped)
    }

    private func isCurrentAgentLoopAttempt(_ generation: UUID) -> Bool {
        !Task.isCancelled && activeVMGeneration == generation
    }

    private static func usageProjectionLoader(config: HarnVMConfig) -> HarnRunSessionViewLoader {
        var viewConfig = config
        let keys = Set(["HARN_PROJECT_ROOT", "HARN_STATE_DIR", "HARN_RUN_DIR", "HARN_WORKTREE_DIR"])
        viewConfig.extraEnvironment = config.extraEnvironment.filter { keys.contains($0.key) }
        return HarnRunSessionViewLoader(config: viewConfig)
    }

    /// A returned `run` has closed its ACP session, so the runtime goes back for the next
    /// prompt at once. Usage is read from the session store by a separate process that can
    /// take seconds on a busy Mac, so it settles off this turn's path: awaiting it here let
    /// a turn started after a Stop run first, and this turn's tail then cleared its state.
    private func releaseRuntimeAndSettleUsage(
        _ lease: HarnWorkspaceRuntime.Lease, usage: HarnInvocationUsage, generation: UUID, conversationID: UUID
    ) {
        let sessionID = lease.turn.bridge.sessionId
        let wasCurrentRun = isCurrentAgentLoopAttempt(generation)
        workspaceRuntime.release(lease)
        Task { [weak self] in
            await usage.settle(sessionID: sessionID)
            self?.recordSettledRunUsage(
                usage, generation: generation, conversationID: conversationID, wasCurrentRun: wasCurrentRun
            )
        }
    }

    /// `wasCurrentRun` says whether this run owned the current-run totals when it ended.
    /// Once a newer run starts, the session's latest projection may already be that run's.
    func recordSettledRunUsage(
        _ settlement: HarnInvocationUsage, generation: UUID, conversationID: UUID, wasCurrentRun: Bool,
        tracker: CostTracker = .shared
    ) {
        guard let measurement = settlement.measurement,
              activeVMGeneration == nil || activeVMGeneration == generation else { return }
        tracker.recordNativeRunUsage(
            sourceID: measurement.executionID, usage: HarnSessionUsage(measurement.usage),
            includeConversation: draftConversationID == conversationID,
            includeCurrentRun: wasCurrentRun
        )
    }

    private func agentLoopFailure(for error: Error, vmBridge: HarnVMBridge) -> HarnTurnFailure {
        if let vmError = error as? HarnVMError {
            // A missing runtime is a setup problem, not a turn problem: it
            // recurs identically until the user fixes it, so it gets the
            // remedy instead of the bridge's termination summary.
            if let setupNotice = HarnPromptFailureNotice.message(for: vmError) {
                return HarnTurnFailure(message: setupNotice)
            }
            if let promptError = vmError.promptErrorData {
                return HarnPromptFailureNotice.failure(for: promptError)
            }
        }
        guard case HarnVMError.processExitedWithError(let code, _) = error else {
            return HarnTurnFailure(message: ErrorFormatting.message(prefix: "Pipeline failed", error: error))
        }
        return HarnTurnFailure(message: pipelineFailureMessage(for: vmBridge, exitCode: code))
    }

    /// Publish a persisted run before any terminal state can trigger a notification.
    private func attachRunRecordFromTrace(_ trace: PipelineTrace, registryID: UUID) -> String? {
        guard let path = trace.runRecord?.absolutePath ?? trace.runRecord?.path,
              !path.isEmpty else { return nil }
        currentRunRecordPath = path
        HarnSessionRegistry.shared.attachRunRecord(id: registryID, path: path)
        return path
    }

    private func refreshTaskState(from bridge: HarnPipelineBridge) {
        pipelineTrace = bridge.trace
        taskState.refreshLive(
            trace: bridge.trace,
            runRecordPath: bridge.trace.runRecord?.absolutePath ?? bridge.trace.runRecord?.path ?? currentRunRecordPath,
            projectRoot: projectRoot
        )
    }

    // MARK: - Context wiring

    private func wireContext(_ context: AgentContext, env: IDEAgentEnvironment) async {
        let acceptedTurn = currentAcceptedAssistantTurn
        context.scanResult = RepoScanner.shared.scanResult
        context.directoryMetadata = await DirectoryMetadataSnapshotLoader.load(projectRoot: projectRoot)
        let mm = MetadataManager(projectRoot: projectRoot)
        mm.metadataStore = context.directoryMetadata ?? DirectoryMetadataStore()
        context.metadataManager = mm
        let hostCallbacks = HostCallbackRegistry()
        registerHostCallbacks(
            hostCallbacks,
            env: env,
            runtimeProvider: context.config?.selectedProvider,
            acceptedTurn: acceptedTurn
        )
        context.hostCallbacks = hostCallbacks
    }

    /// If the pipeline trace contains a final visible response that was never
    /// streamed to the conversation as a chat bubble, create one now.
    private func surfaceFinalResponseIfNeeded(from trace: PipelineTrace, delegate: IDEAgentDelegate) {
        let lastVisibleLLMText: String? = trace.steps.reversed().lazy.compactMap { step in
            step.events.reversed().first(where: {
                $0.kind == .llm && !$0.streamingText.isEmpty && ($0.metadata["user_visible"] as? Bool) == true
            })?.streamingText
        }.first
        let trimmedLLMText = lastVisibleLLMText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let publishedResultText = pipelineResultText?.trimmingCharacters(in: .whitespacesAndNewlines)
        // `host.runtime.set_result` is the pipeline's semantic output. The raw
        // LLM trace is only a recovery source and may still carry protocol
        // control wrappers such as a terminal-only `<done>` block.
        let visibleResponseText = publishedResultText?.isEmpty == false
            ? publishedResultText
            : trimmedLLMText

        if chatMode == .plan, recordPlannerPlanIfNeeded(from: visibleResponseText) {
            return
        }

        // Check if any assistant text entry already exists for this turn.
        let activePath = tree.activePath()
        let lastUserIdx = activePath.lastIndex(where: { $0.entry.kind == .userMessage })
        let turnEntries = lastUserIdx.map { Array(activePath.suffix(from: activePath.index(after: $0))) } ?? []
        let hasAssistantText = turnEntries.contains {
            guard $0.entry.stream == .conversation else { return false }
            switch $0.entry.kind {
            case .assistantText, .plannerQuestion, .plannerPlan:
                return !$0.entry.text.isEmpty
            default:
                return false
            }
        }
        guard !hasAssistantText else { return }

        // Extract visible text from the last user_visible LLM span's streaming output.
        guard let visibleText = visibleResponseText, !visibleText.isEmpty else {
            // A turn that reached its natural end without producing anything the
            // user can read is still an outcome, and until now it was the only
            // one that said nothing at all: the prompt simply vanished (bc#6931).
            //
            // This is not a failure — the caller is about to report `.completed`
            // and `agentDidComplete` — so it must not go through `agentDidFail`,
            // which would clear `isProcessing` and post a competing terminal
            // entry. It is a notice on the turn that did complete.
            agentLog.error("[AgentLoop] turn ended naturally with no user-visible response")
            tree.append(
                entry: .turnOutcomeNotice(HarnPromptFailureNotice.emptyResponseMessage, level: .error),
                parentId: nil
            )
            return
        }

        let nodeId = delegate.agentDidCreateTextNode()
        delegate.agentDidReceiveTextDelta(visibleText, nodeId: nodeId)
    }

    func runGitCommand(_ arguments: [String], root: String) -> String {
        guard let executable = WorkspaceGit.executable() else { return "" }
        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.executableURL = executable
        process.arguments = ["-C", root] + arguments
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        do {
            try ChildProcessLaunch.launch(process)
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return "" }
            let stdout = String(data: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return ""
        }
    }

    func detectBaseBranch(for root: String) async -> String {
        let remoteHead = runGitCommand(["symbolic-ref", "refs/remotes/origin/HEAD"], root: root)
        if !remoteHead.isEmpty, let last = remoteHead.split(separator: "/").last {
            return String(last)
        }
        if !runGitCommand(["rev-parse", "--verify", "main"], root: root).isEmpty {
            return "main"
        }
        if !runGitCommand(["rev-parse", "--verify", "master"], root: root).isEmpty {
            return "master"
        }
        return "main"
    }

    /// What the reader is told when the agent runtime ends a turn without one.
    ///
    /// The last arm used to interpolate `HarnVMBridge.terminationSummary`, which
    /// is literally `"exit <status>: <stderr>"`, so a Rust panic arrived in the
    /// chat as `Error: Pipeline failed (exit 1: thread 'main' panicked at …)`.
    /// The exit status and the runtime's own output go to the log; the reader
    /// gets what happened and what to do (#6669).
    private func pipelineFailureMessage(for vmBridge: HarnVMBridge, exitCode: Int32) -> String {
        let stderr = vmBridge.stderrOutput.lowercased()
        let summary = vmBridge.terminationSummary
        let loggedSummary = summary.isEmpty ? "none" : summary
        agentLog.error(
            "agent runtime ended the turn: exit=\(exitCode) summary=\(loggedSummary)"
        )
        if stderr.contains("network") || stderr.contains("timed out") || stderr.contains("connection") {
            return "The agent stopped after a network interruption. Check the model provider connection, then retry."
        }
        if summary.contains("signal 9") {
            return "The agent was stopped by the system before it finished. Burin recovered — retry the task."
        }
        if summary.contains("signal 15") { return "The agent's runtime was shut down before it replied. Retry the task." }
        return "The agent stopped before it finished the task. Retry the task, or open the transcript for the full failure."
    }

    private func appendHookActivity(text: String) {
        appendActivityNotice(text: text)
    }

    /// One system-authored line on the activity stream: something the turn needs
    /// to tell the reader that is neither the assistant's reply nor a terminal
    /// failure.
    private func appendActivityNotice(text: String) {
        var entry = ChatEntry(kind: .assistantText, text: text)
        entry.origin = .system
        entry.stream = .activity
        tree.append(entry: entry, parentId: nil)
    }

    private func latestAssistantHookMessage() -> String {
        for message in messageHistory.reversed() where (message["role"] as? String) == "assistant" {
            if let content = message["content"] as? String, !content.isEmpty { return content }
            if let blocks = message["content"] as? [[String: Any]] {
                let text = blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
                if !text.isEmpty { return text }
            }
        }
        return ""
    }

    /// The prompt-injection defense posture to push to Harn, or `nil` to leave
    /// the runtime default (spotlight) in effect. The `security.injection_detection`
    /// flag is a kill-switch that defaults on: when an operator disables it, Burin
    /// stops pushing config but the runtime default protection still applies.
    static func resolvedSecurityMode() -> SecurityDetectionMode? {
        guard FeatureFlags.shared.variant("security.injection_detection", fallback: "on").isOn else {
            return nil
        }
        let raw = UserDefaults.standard.string(forKey: SecurityDetectionMode.defaultsKey)
        return raw.flatMap(SecurityDetectionMode.init(rawValue:)) ?? .spotlight
    }

    /// Effective neural guard model for Local ML, or `nil` when none can run.
    /// Preference alone never claims an unavailable model.
    static func resolvedSecurityGuardModel(
        securityMode: SecurityDetectionMode?,
        projectRoot: String?,
        featureFlags: FeatureFlags = .shared,
        companionPresent: Bool? = nil,
        models: [HarnGuardModelInfo]? = nil
    ) async -> String? {
        guard securityMode == .localMl else { return nil }

        let neuralRuntimeFeatureEnabled = featureFlags
            .variant("security.guard_neural_runtime", fallback: "off")
            .isOn
        let neuralCompanionPresent = companionPresent ?? (HarnVMBridge.findGuardNeuralCompanion() != nil)
        let preferredModelID = HarnGuardModelAvailability.preferredModelID()

        // Cheap path: runtime unusable ⇒ no effective neural model.
        if !neuralRuntimeFeatureEnabled || !neuralCompanionPresent {
            return HarnGuardModelAvailability.resolvedSecurityGuardModel(
                securityMode: securityMode,
                preferredModelID: preferredModelID,
                models: models ?? [],
                neuralRuntimeFeatureEnabled: neuralRuntimeFeatureEnabled,
                neuralCompanionPresent: neuralCompanionPresent
            )
        }

        // Always refresh inventory for agent config. A short-lived process cache
        // can claim a model that was removed or failed verification outside the
        // Settings panel; execution must not push a stale guard_model id.
        let resolvedModels: [HarnGuardModelInfo]
        if let models {
            resolvedModels = models
        } else {
            do {
                let snapshot = try await HarnGuardModelManager().snapshot(projectRoot: projectRoot)
                HarnGuardModelSnapshotCache.store(snapshot, projectRoot: projectRoot)
                resolvedModels = snapshot.models
            } catch {
                // Without an inventory we cannot honestly claim a neural model.
                return nil
            }
        }

        return HarnGuardModelAvailability.resolvedSecurityGuardModel(
            securityMode: securityMode,
            preferredModelID: preferredModelID,
            models: resolvedModels,
            neuralRuntimeFeatureEnabled: neuralRuntimeFeatureEnabled,
            neuralCompanionPresent: neuralCompanionPresent
        )
    }
}
