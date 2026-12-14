// Headless agent session setup and host bindings.

import Foundation

private let pipelineRunnerLogger = BurinLogger(subsystem: "com.burin.code", category: "AgentPipelineRunner")

// swiftlint:disable type_body_length
public class AgentPipelineRunner {
    private enum RunOutcome {
        case completed(summary: String, lastAssistantMessage: String, transcriptPath: String)
        case cancelled
        case failed(String)
    }

    private let config: AgentPipelineConfig
    // Strong references: these must stay alive for the entire pipeline run,
    // including async host calls (llm_call) in late phases like validation rescue.
    private var environment: (any AgentEnvironment)?
    private var delegate: (any AgentDelegate)?

    /// Set to true to cancel the run after the current builtin finishes.
    public var isCancelling: Bool = false

    /// Active VM bridge — stored so cancel() can terminate the process.
    private var activeVMBridge: HarnVMBridge?

    /// Session-scoped watcher that bumps `project_config_seq` when a project
    /// instruction file (AGENTS.md / CLAUDE.md / .cursorrules / .cursor/rules)
    /// changes on disk (bc#5379). Created and started at the top of `run` and
    /// stopped when the run ends; `makePipelineInputValue` reads its counter so
    /// a mid-session edit re-walks the project rules on the next turn instead of
    /// serving them stale for the whole session.
    private var projectConfigWatcher: ProjectConfigWatcher?

    /// The registered Harn session this run records into, so a notice raised
    /// while building pipeline input reaches the transcript and not only the
    /// live warning channel (bc#8911). Set once the session is registered.
    private var transcriptSessionId: UUID?

    /// The pipeline trace from the last run (for UI display).
    public private(set) var lastTrace: PipelineTrace?

    /// Text supplied through `host.runtime.set_result` by the last pipeline run.
    public private(set) var lastResultText: String?

    /// Measured only when the running session requests its host input.
    public private(set) var lastPipelineInputKeys: [String]?
    public private(set) var lastCompletionReceipt: HarnCompletionReceiptVerdict?

    /// Optional canonical transcript store. When set, the runner attaches
    /// it to every `HarnHostServer` it spawns so canonical
    /// `tool_call` / `tool_call_update` events are routed through
    /// `TranscriptACPRouter` into one shared store. The TUI bridge and
    /// IDE agent sidebar both consume that store. Leave nil on codepaths
    /// that don't render a transcript, such as notebook cell runners
    /// that own their own state. Tool activity still reaches the
    /// delegate without a store (bc#6678).
    public var transcriptStore: TranscriptStore?

    /// Lazily built BurinCore librarian registry. Mirrors `HarnHostServer`'s
    /// single-writer convention; the runner is only used from one `run(...)`
    /// call at a time.
    private var lazyLibrarianRegistry: LibrarianRegistry?

    private func librarianRegistry() async -> LibrarianRegistry {
        if let existing = lazyLibrarianRegistry {
            return existing
        }
        let registry = await LibrarianRegistryBuilder.makeCoreRegistry()
        lazyLibrarianRegistry = registry
        return registry
    }

    public init(
        config: AgentPipelineConfig,
        environment: any AgentEnvironment,
        delegate: any AgentDelegate
    ) {
        self.config = config
        self.environment = environment
        self.delegate = delegate
    }

    public func cancel() {
        isCancelling = true
        activeVMBridge?.cancel()
    }

    /// Forwards a pipeline-failure event to the process-wide
    /// `CrashReporting.shared`. When crash reporting is disabled this
    /// is a no-op (the shared reporter is `NoOpCrashReporter`), so the
    /// call is safe to leave unconditional at every failure site.
    private func reportPipelineFailure(
        message: String,
        sessionID: String?,
        phase: String,
        exitCode: Int32? = nil,
        detail: String? = nil,
        env: any AgentEnvironment
    ) {
        let reporter = CrashReporting.shared
        guard reporter.isEnabled else { return }
        let host = reporter.host.isEmpty ? "AgentPipelineRunner" : reporter.host
        let event = CrashEvent.pipelineFailure(
            host: host,
            message: message,
            sessionID: sessionID,
            pipelinePath: config.pipelineName,
            modelID: config.selectedModelId,
            provider: config.selectedProvider,
            projectRoot: env.projectRoot,
            phase: phase,
            exitCode: exitCode,
            detail: detail
        )
        reporter.report(event)
    }

    /// Register the host callbacks every agent pipeline relies on: the
    /// set_result text and pipeline_input. The providers.toml
    /// QC-model lookup is served by the runtime builtin handler in
    /// HarnHostServer+HostCapabilities, not here.
    func makeBaseHostCallbacks(task: String, environment env: AgentEnvironment) -> HostCallbackRegistry {
        let callbacks = HostCallbackRegistry()
        callbacks.register("host.runtime.set_result") { [weak self] args in
            self?.lastResultText = args["text"]?.asString ?? ""
            return .bool(true)
        }
        callbacks.register("host.runtime.pipeline_input") { _ in
            self.makePipelineInputValue(task: task, environment: env)
        }
        return callbacks
    }

    // Run the agent pipeline for a given task.
    //
    /// Outcome of the inner agent-loop attempt loop, captured so the
    /// post-loop finalize step in `run()` stays linear (binary + pipeline
    /// preflight at the top, session-end + harvests at the bottom, the
    /// stop-hook retry machinery boxed into a helper in between).
    private struct AttemptLoopOutcome {
        let sessionOutcome: String
        let finalAssistantMessage: String
        let finalTranscriptPath: String
    }

    /// Inputs `run()` needs after binary + pipeline preflight succeeds.
    /// Failures emit their own `del.agentDidFail` and crash-report calls
    /// before returning nil, so the caller just bails out cleanly.
    private struct RuntimePreflight {
        let binaryPath: String
        let vmConfig: HarnVMConfig
        let pipelinePath: String
    }

    /// Bundle of "this agent run's identity and host bindings" — the four
    /// values that travel together across the attempt loop, stop-hook
    /// handler, and session-end finalize. Folding them into a struct lets
    /// each helper take a small, meaningful argument list instead of
    /// re-listing the same four positional parameters at every callsite.
    private struct RunSessionRuntime {
        let env: any AgentEnvironment
        let del: any AgentDelegate
        let sessionId: UUID
        let hookSessionID: String
    }

    private func buildAgentContext(task: String, env: any AgentEnvironment) -> AgentContext {
        let context = AgentContext(
            projectRoot: env.projectRoot,
            task: task,
            config: config
        )
        context.scanResult = env.scanResult
        context.directoryMetadata = DirectoryMetadataStore.load(from: env.projectRoot)
        let mm = MetadataManager(projectRoot: env.projectRoot)
        mm.metadataStore = context.directoryMetadata ?? DirectoryMetadataStore()
        context.metadataManager = mm
        context.hostCallbacks = makeBaseHostCallbacks(task: task, environment: env)
        if let toolExec = env.toolExecutor {
            context.templateLibrary = toolExec.templateLibrary
        }
        // Agent registration in the workspace registry now lives entirely
        // in the Harn pipeline (see `host_codeindex_ensure_agent_registered`
        // in lib/host/codeindex.harn). The pipeline registers an id on
        // first lock attempt and the hostlib reaps stale agents whose
        // last-seen timestamp ages out — no Swift-side heartbeat loop
        // needed any more.
        return context
    }

    private func resolveRuntimePreflight(env: any AgentEnvironment, del: any AgentDelegate) -> RuntimePreflight? {
        var vmEnvironment = HarnVMBridge.runtimeEnvironment(
            projectRoot: env.projectRoot,
            baseEnvironment: config.extraEnvironment
        )
        let selectedProviders = [
            config.selectedProvider,
            config.executorProvider,
            config.smartProvider
        ].compactMap { $0 }
        if selectedProviders.contains("together"),
           vmEnvironment["HARN_RATE_LIMIT_TOGETHER_RPM"] == nil,
           ProcessInfo.processInfo.environment["HARN_RATE_LIMIT_TOGETHER_RPM"] == nil {
            vmEnvironment["HARN_RATE_LIMIT_TOGETHER_RPM"] = "500"
        }
        let vmConfig = HarnVMConfig(
            binaryPath: config.harnBinaryPath,
            timeoutSeconds: config.maxDurationSeconds,
            extraEnvironment: vmEnvironment,
            spendingLimits: AgentSettings.load().spendingLimits.resolved,
            tracksWorkspaceCheckpoints: true
        )
        guard let binaryPath = HarnVMBridge.findPreferredHarnBinary(
            config: vmConfig,
            preferGuardNeural: config.shouldPreferGuardNeuralRuntime()
        ) else {
            let msg = "Harn VM binary not found. Install harn or run scripts/fetch-harn.sh"
            del.agentDidFail(error: msg)
            reportPipelineFailure(message: msg, sessionID: nil, phase: "preflight.binary", env: env)
            return nil
        }
        let resolvedPipelineName = Self.resolvedEntryPipelineName(requested: config.pipelineName)
        guard let pipelinePath = HarnVMBridge.resolvePipelineWithFallback(
            named: resolvedPipelineName,
            projectRoot: env.projectRoot
        ) else {
            let msg = "No Harn pipeline found (tried \(resolvedPipelineName).harn)"
            del.agentDidFail(error: msg)
            reportPipelineFailure(message: msg, sessionID: nil, phase: "preflight.pipeline", env: env)
            return nil
        }
        return RuntimePreflight(binaryPath: binaryPath, vmConfig: vmConfig, pipelinePath: pipelinePath)
    }

    /// Run the agent pipeline.
    ///
    /// `preSessionReminders` carries host-side ambient context emitted before
    /// the runner takes over — typically reminders parsed from a
    /// `UserPromptSubmit` hook in the caller. They merge
    /// with reminders from this runner's `SessionStart` hook and emit through
    /// `session/remind` on the next VM start (B-02 / harn#1816).
    public func run(task: String, preSessionReminders: [ReminderSpec] = []) async {
        lastResultText = nil
        lastPipelineInputKeys = nil
        lastCompletionReceipt = nil
        guard let env = environment, let del = delegate else { return }

        // Watch project instruction files for the life of this session so a
        // mid-session edit bumps `project_config_seq` and re-walks the project
        // rules next turn (bc#5379). Best-effort — an unstartable watcher leaves
        // the token at 0, i.e. the pre-wiring next-session behavior.
        let configWatcher = ProjectConfigWatcher(projectRoot: env.projectRoot)
        configWatcher.start()
        projectConfigWatcher = configWatcher
        defer {
            configWatcher.stop()
            projectConfigWatcher = nil
        }

        let context = buildAgentContext(task: task, env: env)
        guard let preflight = resolveRuntimePreflight(env: env, del: del) else { return }

        env.agentRunDidStart()
        defer { env.agentRunDidFinish() }

        let sessionId = await registerAgentSession(
            env: env,
            pipelinePath: preflight.pipelinePath,
            task: task
        )
        transcriptSessionId = sessionId
        defer { transcriptSessionId = nil }

        let pythonEnvironmentNotice = await HarnPythonEnvironmentStartup.notice(
            launcher: HarnVMBridge.findRuntimeLauncher(config: preflight.vmConfig, preferGuardNeural: config.shouldPreferGuardNeuralRuntime()),
            projectRoot: env.projectRoot,
            mode: env.agentMode.rawValue.lowercased(),
            environment: preflight.vmConfig.extraEnvironment
        )
        if isCancelling || Task.isCancelled {
            del.agentDidCancel()
            await HarnSessionRegistryAccess.updateState(id: sessionId, state: .finished)
            return
        }
        if let pythonEnvironmentNotice {
            del.agentDidReceiveWarning(pythonEnvironmentNotice)
        }

        let hookSessionID = sessionId.uuidString
        let sessionStartResponse = await env.executeHook(
            HookExecutionRequest(
                event: .sessionStart,
                payload: sessionStartHookPayload(
                    task: task,
                    model: config.selectedModelId,
                    env: env,
                    sessionID: hookSessionID
                )
            )
        )
        if let blocked = sessionStartResponse.blockedMessage {
            del.agentDidFail(error: blocked)
            reportPipelineFailure(
                message: "SessionStart hook blocked: \(blocked)",
                sessionID: hookSessionID,
                phase: "hook.session_start",
                env: env
            )
            await HarnSessionRegistryAccess.updateState(id: sessionId, state: .failed, failureReason: blocked)
            return
        }

        let contextDigestReminders = await ContextDigestReminderBuilder.budgetedReminders(
            projectRoot: env.projectRoot,
            extraEnvironment: config.extraEnvironment,
            scanResult: env.scanResult
        )
        let runtime = RunSessionRuntime(env: env, del: del, sessionId: sessionId, hookSessionID: hookSessionID)
        let attemptResult = await runAttemptLoop(
            initialTask: task,
            initialReminders: preSessionReminders + sessionStartResponse.reminders + contextDigestReminders,
            preflight: preflight,
            context: context,
            runtime: runtime
        )

        await finalizeAgentRun(outcome: attemptResult, runtime: runtime)
        harvestForPromptLibrarian(
            sessionID: hookSessionID,
            firstUserMessage: task,
            projectRoot: env.projectRoot
        )
    }

    private func runAttemptLoop(
        initialTask: String,
        initialReminders: [ReminderSpec],
        preflight: RuntimePreflight,
        context: AgentContext,
        runtime: RunSessionRuntime
    ) async -> AttemptLoopOutcome {
        var pendingTask = initialTask
        var pendingReminders = initialReminders
        var stopHookActive = false
        var sessionOutcome = "failed"
        var finalAssistantMessage = ""
        var finalTranscriptPath = ""
        let maxStopHookRetries = 3

        attemptLoop: for attempt in 0..<maxStopHookRetries {
            let outcome = await runViaRustVM(
                binaryPath: preflight.binaryPath,
                vmConfig: preflight.vmConfig,
                pipelinePath: preflight.pipelinePath,
                task: pendingTask,
                context: context,
                env: runtime.env,
                del: runtime.del,
                sessionId: runtime.sessionId,
                hookSessionID: runtime.hookSessionID,
                stopHookActive: stopHookActive,
                preSessionReminders: pendingReminders
            )
            pendingReminders = []

            switch outcome {
            case .completed(let summary, let lastAssistantMessage, let transcriptPath):
                finalAssistantMessage = lastAssistantMessage
                finalTranscriptPath = transcriptPath
                let stopDecision = await handleStopHookOutcome(
                    completion: CompletionFrame(
                        summary: summary,
                        lastAssistantMessage: lastAssistantMessage,
                        transcriptPath: transcriptPath
                    ),
                    retry: StopHookRetryState(
                        stopHookActive: stopHookActive,
                        attempt: attempt,
                        maxAttempts: maxStopHookRetries
                    ),
                    runtime: runtime
                )
                switch stopDecision {
                case .completed:
                    sessionOutcome = "completed"
                    break attemptLoop
                case .failed:
                    sessionOutcome = "failed"
                    break attemptLoop
                case .retry(let followUpTask, let reminders):
                    pendingTask = followUpTask
                    pendingReminders = reminders
                    stopHookActive = true
                    continue
                }

            case .cancelled:
                runtime.del.agentDidCancel()
                // A stop the user asked for is not a failure; the chat path
                // records it the same way.
                await HarnSessionRegistryAccess.updateState(id: runtime.sessionId, state: .finished)
                sessionOutcome = "cancelled"
                break attemptLoop

            case .failed(let error):
                runtime.del.agentDidFail(error: error)
                reportPipelineFailure(
                    message: error,
                    sessionID: runtime.hookSessionID,
                    phase: "vm.run",
                    env: runtime.env
                )
                await HarnSessionRegistryAccess.updateState(id: runtime.sessionId, state: .failed, failureReason: error)
                sessionOutcome = "failed"
                break attemptLoop
            }
        }

        return AttemptLoopOutcome(
            sessionOutcome: sessionOutcome,
            finalAssistantMessage: finalAssistantMessage,
            finalTranscriptPath: finalTranscriptPath
        )
    }

    /// Decision returned by `handleStopHookOutcome` to the main attempt loop.
    private enum StopHookDecision {
        /// The Stop hook approved completion. Outer loop should break.
        case completed
        /// The Stop hook blocked completion and we have run out of retries.
        case failed
        /// The Stop hook blocked completion and asked for another attempt.
        /// `task` is the new user-turn body (the blocked message itself),
        /// `reminders` are the hook-emitted reminders staged for the next
        /// VM start via `session/remind`.
        case retry(task: String, reminders: [ReminderSpec])
    }

    /// Snapshot of what the VM produced before the Stop hook runs. The
    /// summary lands on `del.agentDidComplete`; the assistant message and
    /// transcript path feed `stopHookPayload`.
    private struct CompletionFrame {
        let summary: String
        let lastAssistantMessage: String
        let transcriptPath: String
    }

    /// Retry-loop bookkeeping for the Stop-hook decision. `stopHookActive`
    /// is set on the previous attempt's response so the next payload
    /// flags it; `attempt` is 0-based; `maxAttempts` is the loop budget.
    private struct StopHookRetryState {
        let stopHookActive: Bool
        let attempt: Int
        let maxAttempts: Int
    }

    private func handleStopHookOutcome(
        completion: CompletionFrame,
        retry: StopHookRetryState,
        runtime: RunSessionRuntime
    ) async -> StopHookDecision {
        let stopResponse = await runtime.env.executeHook(
            HookExecutionRequest(
                event: .stop,
                payload: stopHookPayload(
                    lastAssistantMessage: completion.lastAssistantMessage,
                    transcriptPath: completion.transcriptPath,
                    env: runtime.env,
                    model: config.selectedModelId,
                    sessionID: runtime.hookSessionID,
                    stopHookActive: retry.stopHookActive
                )
            )
        )

        if let blocked = stopResponse.blockedMessage {
            if retry.attempt + 1 >= retry.maxAttempts {
                let msg = "Stop hook kept blocking completion: \(blocked)"
                runtime.del.agentDidFail(error: msg)
                reportPipelineFailure(
                    message: msg,
                    sessionID: runtime.hookSessionID,
                    phase: "hook.stop",
                    env: runtime.env
                )
                await HarnSessionRegistryAccess.updateState(id: runtime.sessionId, state: .failed, failureReason: msg)
                return .failed
            }
            runtime.del.agentDidReceiveWarning("Stop hook requested continuation: \(blocked)")
            // The blocked message becomes the next user turn. Hook reminders
            // ride along via `session/remind` on the next VM start so they
            // arrive as typed `system_reminder` lifecycle events rather
            // than a `<stop-hook-feedback>` user-message blob.
            runtime.env.appendMessage(["role": "user", "content": blocked])
            await HarnSessionRegistryAccess.appendTranscript(
                id: runtime.sessionId,
                message: ["role": "user", "content": blocked]
            )
            return .retry(task: blocked, reminders: stopResponse.reminders)
        }

        for warning in stopResponse.warnings {
            runtime.del.agentDidReceiveWarning("Hook warning: \(warning)")
        }
        runtime.del.agentDidComplete(summary: completion.summary)
        await HarnSessionRegistryAccess.updateState(id: runtime.sessionId, state: .finished)
        return .completed
    }

    /// Fire the `SessionEnd` hook, surface its warnings, and kick off the
    /// background auto-memory harvest. Extracted from `run()` so the
    /// finalize step doesn't push the body length budget.
    private func finalizeAgentRun(outcome: AttemptLoopOutcome, runtime: RunSessionRuntime) async {
        let sessionEndResponse = await runtime.env.executeHook(
            HookExecutionRequest(
                event: .sessionEnd,
                payload: sessionEndHookPayload(
                    outcome: outcome.sessionOutcome,
                    transcriptPath: outcome.finalTranscriptPath,
                    env: runtime.env,
                    model: config.selectedModelId,
                    sessionID: runtime.hookSessionID,
                    lastAssistantMessage: outcome.finalAssistantMessage
                )
            )
        )
        if let blocked = sessionEndResponse.blockedMessage {
            runtime.del.agentDidReceiveWarning("SessionEnd hook reported block: \(blocked)")
        }
        for warning in sessionEndResponse.warnings {
            runtime.del.agentDidReceiveWarning("Hook warning: \(warning)")
        }
    }

    private func harvestForPromptLibrarian(
        sessionID: String,
        firstUserMessage: String,
        projectRoot: String
    ) {
        let trimmed = firstUserMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let store = try PromptLibrarianStore(projectRoot: projectRoot)
            try store.harvestConversation(
                PromptLibrarianHarvestedConversation(
                    id: sessionID,
                    tenantID: store.tenantID,
                    text: trimmed,
                    capturedAt: Date()
                )
            )
        } catch {
            pipelineRunnerLogger.info(
                "prompt-librarian harvest skipped: \(error.localizedDescription)"
            )
        }
    }

    private func registerAgentSession(
        env: any AgentEnvironment,
        pipelinePath: String,
        task: String
    ) async -> UUID {
        let sessionId = UUID()
        let label = HarnSessionEntry.title(forTask: task, fallback: "Agent session")
        await HarnSessionRegistryAccess.register(HarnSessionEntry(
            id: sessionId,
            kind: .agentLoop,
            label: label,
            projectRoot: env.projectRoot,
            pipelinePath: pipelinePath,
            task: task,
            model: config.selectedModelId,
            provider: config.selectedProvider,
            state: .running
        ))
        return sessionId
    }

    /// Say once, in plain words, that instruction-file watching has stalled
    /// and the files are being checked each turn instead (bc#8875). The
    /// watcher returns this exactly once per session, so this is not a
    /// per-turn nag; a warning repeated every turn is how a real warning
    /// stops being read. Silence here is the healthy case.
    ///
    /// The live warning is shown once to whoever is watching; the transcript
    /// is what survives the session, so the same line is recorded there too
    /// (bc#8911).
    func deliverStalledWatchNotice(from watcher: ProjectConfigWatcher?, sessionId: UUID?) {
        guard let notice = watcher?.takeStalledNotice() else { return }
        delegate?.agentDidReceiveWarning(notice)
        if let sessionId {
            HarnSessionRegistryAccess.enqueueTranscriptAppend(
                id: sessionId,
                message: ["role": "system", "content": notice]
            )
        }
    }

    func makePipelineInputValue(task: String = "", environment: any AgentEnvironment) -> HarnValue {
        var payload: [String: HarnValue] = [:]
        payload["selected_reasoning_policy"] = .string("auto")
        if let selectedToolFormat = ProviderRegistry.shared.resolve(modelID: config.selectedModelId)?.toolFormat {
            payload["selected_tool_format"] = .string(selectedToolFormat)
        }
        if let contextWindow = config.effectiveSelectedContextWindow() {
            payload["selected_model_context_window"] = .int(contextWindow)
        }
        if let executorModelId = config.executorModelId, !executorModelId.isEmpty {
            payload["executor_model"] = .string(executorModelId)
        }
        if let executorProvider = config.executorProvider, !executorProvider.isEmpty {
            payload["executor_provider"] = .string(executorProvider)
        }
        if let smartModelId = config.smartModelId, !smartModelId.isEmpty {
            payload["smart_model"] = .string(smartModelId)
            payload["smart_reasoning_policy"] = .string("auto")
            // An explicitly pinned format wins; else fall back to the
            // catalog's preferred format for the model. (Ranked targets are
            // derived in Harn — lib/runtime/smart-escalation.harn — so this
            // path only carries operator overrides.)
            let smartToolFormat = config.smartToolFormat
                .flatMap { $0.isEmpty ? nil : $0 }
                ?? ProviderRegistry.shared.resolve(modelID: smartModelId)?.toolFormat
            if let smartToolFormat {
                payload["smart_tool_format"] = .string(smartToolFormat)
            }
        }
        if let smartProvider = config.smartProvider, !smartProvider.isEmpty {
            payload["smart_provider"] = .string(smartProvider)
        }
        payload["timeout_seconds"] = .float(config.maxDurationSeconds)
        // Capture effective values and local requests atomically for the sandbox.
        let flagSnapshot = FeatureFlags.shared.snapshot()
        payload["feature_flag_variants"] = .dict(flagSnapshot.variants.mapValues { HarnValue.string($0) })
        payload["feature_flag_requests"] = .dict([
            "variants": .dict(flagSnapshot.requestedVariants.mapValues { HarnValue.string($0) }),
            "valid": .bool(flagSnapshot.requestsValid)
        ])
        payload["enable_reflection"] = .bool(config.enableReflection)
        // Session-stable bootstrap invalidation token (bc#5379). Read fresh here
        // so a watcher-driven bump between turns re-walks the project-rules
        // subtree on the next turn while staying stable within a turn; absent a
        // watcher this is 0 and the block is served session-stable.
        payload["project_config_seq"] = .int(projectConfigWatcher?.currentSeq() ?? 0)
        deliverStalledWatchNotice(from: projectConfigWatcher, sessionId: transcriptSessionId)
        payload["plan_only"] = .bool(config.planOnly)
        payload["approval_policy"] = PermissionPolicyStore(projectRoot: environment.projectRoot)
            .harnApprovalPolicy(mode: config.approvalMode)
        payload["approval_resolver"] = .string(config.approvalResolver.rawValue)
        // Prompt-injection defense posture. Pushed when the user picked a mode,
        // or when the `security.default_posture` rollout flag supplies a stronger
        // default; otherwise the Harn runtime default (spotlight) stays in effect.
        if let securityMode = config.effectiveSecurityMode() {
            var securityPolicy: [String: HarnValue] = ["mode": .string(securityMode.harnMode)]
            if securityMode == .localMl,
               let guardModel = config.securityGuardModel?.trimmingCharacters(in: .whitespacesAndNewlines),
               !guardModel.isEmpty {
                securityPolicy["guard_model"] = .string(guardModel)
            }
            payload["security_policy"] = .dict(securityPolicy)
        }
        if let verifyCommand = config.verifyCommand, !verifyCommand.isEmpty {
            payload["verify_command"] = .string(verifyCommand)
        }
        addCLIResumeOptions(to: &payload)

        var execution: [String: HarnValue] = ["cwd": .string(environment.projectRoot)]
        if let worktree = environment.worktreeInfo {
            var worktreePayload: [String: HarnValue] = [
                "repo": .string(worktree.mainRepoPath),
                "branch": .string(worktree.currentBranch)
            ]
            if let baseBranch = worktree.baseBranch, !baseBranch.isEmpty {
                worktreePayload["base_ref"] = .string(baseBranch)
            }
            execution["worktree"] = .dict(worktreePayload)
        }
        payload["execution"] = .dict(execution)
        return .dict(AgentPipelineInput.build(
            task: task,
            model: (config.selectedModelId, config.selectedProvider),
            mode: environment.agentMode.rawValue.lowercased(),
            webToolsEnabled: environment.webToolsEnabled,
            dryRun: config.dryRun,
            fields: payload
        ))
    }

    private func addCLIResumeOptions(to payload: inout [String: HarnValue]) {
        if let resumeSessionId = config.resumeSessionId, !resumeSessionId.isEmpty {
            payload["transcript"] = .dict(["session_id": .string(resumeSessionId)])
        }
        if let resumeStatePath = config.resumeStatePath, !resumeStatePath.isEmpty {
            payload["resume_path"] = .string(resumeStatePath)
        }
        let persistStatePath = config.persistStatePath ?? config.resumeStatePath
        if let persistStatePath, !persistStatePath.isEmpty {
            payload["persist_path"] = .string(persistStatePath)
        }
    }

    // MARK: - Rust VM Execution

    // swiftlint:disable:next function_parameter_count
    private func runViaRustVM(
        binaryPath: String,
        vmConfig: HarnVMConfig,
        pipelinePath: String,
        task: String,
        context: AgentContext,
        env: any AgentEnvironment,
        del: any AgentDelegate,
        sessionId: UUID,
        hookSessionID: String,
        stopHookActive: Bool,
        preSessionReminders: [ReminderSpec] = []
    ) async -> RunOutcome {
        lastResultText = nil
        let bridge = HarnPipelineBridge(
            agentDelegate: del,
            startTime: Date(),
            workspaceAnchorProjectRoot: env.projectRoot
        )
        let registry = await librarianRegistry()
        bridge.recordContextReadiness(
            await ProjectContextReadiness.capture(
                projectRoot: env.projectRoot,
                scanResult: env.scanResult,
                metadataStore: context.metadataManager?.metadataStore ?? context.directoryMetadata,
                librarianRegistry: registry
            )
        )
        let turn = HarnAgentTurn(binaryPath: binaryPath, config: vmConfig)
        let vmBridge = turn.bridge
        activeVMBridge = vmBridge
        let hostServer = HarnHostServer(
            context: context,
            environment: env,
            delegate: del,
            pipelineBridge: bridge,
            librarianRegistry: registry
        )
        hostServer.harnSessionId = sessionId
        hostServer.hookSessionID = hookSessionID
        hostServer.stopHookActive = stopHookActive
        hostServer.transcriptStore = transcriptStore
        hostServer.attach(to: vmBridge)
        defer {
            lastPipelineInputKeys = hostServer.latestPipelineInputKeys
            lastCompletionReceipt = hostServer.latestCompletionReceipt
        }
        if !task.isEmpty {
            await HarnSessionRegistryAccess.appendTranscript(
                id: sessionId,
                message: ["role": "user", "content": task]
            )
        }

        do {
            let receipt = try await turn.run(.init(
                pipelinePath: pipelinePath,
                task: task,
                projectRoot: env.projectRoot,
                preSessionReminders: preSessionReminders,
                agentMode: env.agentMode.rawValue.lowercased()
            ))
            lastTrace = bridge.trace
            hostServer.flushPendingAssistantTranscript()

            if receipt.completedNaturally {
                activeVMBridge = nil
                return completedRun(bridge: bridge, env: env, del: del)
            }
            let stderr = vmBridge.stderrOutput
            activeVMBridge = nil
            if let terminal = receipt.terminal {
                return .failed(HarnPromptFailureNotice.message(
                    for: terminal,
                    lastProviderError: bridge.trace.lastProviderFailureMessage,
                    keyRejection: bridge.trace.lastKeyRejection
                ))
            }
            return .failed("Harn returned no terminal outcome (exit \(receipt.exitCode)): \(stderr.prefix(500))")
        } catch {
            lastTrace = bridge.trace
            hostServer.flushPendingAssistantTranscript()
            activeVMBridge = nil
            if isCancelling || Task.isCancelled {
                return .cancelled
            }
            return .failed("Rust VM bridge failed: \(error.localizedDescription)")
        }
    }

    private func completedRun(
        bridge: HarnPipelineBridge,
        env: any AgentEnvironment,
        del: any AgentDelegate
    ) -> RunOutcome {
        let resultText = (lastResultText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !resultText.isEmpty {
            let nodeId = del.agentDidCreateTextNode()
            del.agentDidReceiveTextDelta(resultText, nodeId: nodeId)
            env.appendMessage(["role": "assistant", "content": resultText])
        }
        let transcriptPath = bridge.trace.runRecord?.absolutePath ?? bridge.trace.runRecord?.path ?? ""
        return .completed(
            summary: bridge.summary(),
            lastAssistantMessage: resultText.isEmpty ? latestAssistantMessage(in: env.messageHistory) : resultText,
            transcriptPath: transcriptPath
        )
    }

    private func sessionStartHookPayload(
        task: String,
        model: String,
        env: any AgentEnvironment,
        sessionID: String
    ) -> [String: Any] {
        [
            "session_id": sessionID,
            "transcript_path": "",
            "cwd": env.projectRoot,
            "permission_mode": env.agentMode.rawValue.lowercased(),
            "hook_event_name": HookEvent.sessionStart.rawValue,
            "prompt": task,
            "source": "host",
            "model": model
        ]
    }

    // swiftlint:disable:next function_parameter_count
    private func stopHookPayload(
        lastAssistantMessage: String,
        transcriptPath: String,
        env: any AgentEnvironment,
        model: String,
        sessionID: String,
        stopHookActive: Bool
    ) -> [String: Any] {
        [
            "session_id": sessionID,
            "transcript_path": transcriptPath,
            "cwd": env.projectRoot,
            "permission_mode": env.agentMode.rawValue.lowercased(),
            "hook_event_name": HookEvent.stop.rawValue,
            "last_assistant_message": lastAssistantMessage,
            "model": model,
            "stop_hook_active": stopHookActive
        ]
    }

    // swiftlint:disable:next function_parameter_count
    private func sessionEndHookPayload(
        outcome: String,
        transcriptPath: String,
        env: any AgentEnvironment,
        model: String,
        sessionID: String,
        lastAssistantMessage: String
    ) -> [String: Any] {
        [
            "session_id": sessionID,
            "transcript_path": transcriptPath,
            "cwd": env.projectRoot,
            "permission_mode": env.agentMode.rawValue.lowercased(),
            "hook_event_name": HookEvent.sessionEnd.rawValue,
            "outcome": outcome,
            "model": model,
            "last_assistant_message": lastAssistantMessage
        ]
    }

    private func latestAssistantMessage(in history: [[String: Any]]) -> String {
        for message in history.reversed() where (message["role"] as? String) == "assistant" {
            if let content = message["content"] as? String, !content.isEmpty {
                return content
            }
            if let blocks = message["content"] as? [[String: Any]] {
                let text = blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
                if !text.isEmpty {
                    return text
                }
            }
        }
        return ""
    }

    // MARK: - Pipeline entry selection

    /// Canonical default entry for agent turns on every surface.
    public static let defaultEntryPipelineName = "mode/auto"

    public static func resolvedEntryPipelineName(requested: String) -> String {
        let normalized = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty ? defaultEntryPipelineName : normalized
    }

    // MARK: - MCP Config

    /// Load MCP server configs from user config and trusted project-local `.burin/mcp.json`.
    /// Returns a list of server dicts with {name, command, args, env} for harn's mcp_connect.
    public static func loadMCPConfig(
        projectRoot: String,
        workspaceTrust: WorkspaceTrustLevel? = nil
    ) -> HarnValue {
        var servers: [HarnValue] = []
        let projectPath = (projectRoot as NSString).appendingPathComponent(".burin/mcp.json")
        let trustLevel = WorkspaceTrustStore.effectiveTrustLevel(
            projectRoot: projectRoot,
            explicitTrust: workspaceTrust
        )
        let paths = trustLevel.allowsProjectCapabilities
            ? [BurinPlatformPaths.burinFile("mcp.json"), projectPath]
            : [BurinPlatformPaths.burinFile("mcp.json")]

        for configPath in paths {
            guard let data = FileManager.default.contents(atPath: configPath),
                  let document = try? MCPConfigDocument.decode(from: data) else {
                continue
            }

            for (name, config) in document.orderedServers {
                guard let command = config.command else { continue }
                let args = MCPFilesystemConfig.normalizedArguments(
                    config.args,
                    projectRoot: projectRoot
                )

                guard config.effectiveTransport == "stdio" else { continue }

                let resolvedCommand = command == "harn"
                    ? HarnVMBridge.findHarnBinary(config: HarnVMConfig()) ?? command
                    : command
                var runtimeConfig: [String: HarnValue] = [
                    "name": .string(name),
                    "command": .string(resolvedCommand),
                    "args": .list(args.map { .string($0) }),
                    "env": .dict(config.env.mapValues { .string($0) }),
                    "cwd": .string(projectRoot)
                ]
                if config.eagerSchemas {
                    runtimeConfig["eager_schemas"] = .bool(true)
                }
                servers.append(.dict(runtimeConfig))
            }
        }

        return .list(servers)
    }
}
// swiftlint:enable type_body_length
