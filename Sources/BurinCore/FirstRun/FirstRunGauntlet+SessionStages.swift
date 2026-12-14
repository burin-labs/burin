//
//  FirstRunGauntlet+SessionStages.swift
//  BurinCore
//
//  The stages that actually take a turn: open a session, run the first agent
//  turn through the real pipeline with a replayed model, and read what a broken
//  run says about itself.
//

import Foundation

extension FirstRunGauntlet {

    // MARK: - Stage 4: session/new

    /// Open one real ACP session against the resolved runtime.
    ///
    /// Deliberately separate from the first-turn stage and deliberately tiny.
    /// If the handshake is what is broken, a full `mode/auto` turn fails far
    /// downstream of the cause; a probe pipeline that only sets a result gives
    /// the handshake its own verdict in a couple of seconds.
    func probeSessionNew(context: inout FirstRunGauntletContext) async -> StageOutcome {
        guard let workspace = context.workspace else {
            return .fail(.gauntletSetupFailed, "stage ran without a provisioned workspace")
        }
        guard workspace.isProjectTrusted() else {
            return .fail(
                .workspaceUntrusted,
                "the scratch project is not in the trust ledger at \(workspace.burinHome), "
                    + "so every mutating tool in a turn would be refused"
            )
        }

        let runner = LightweightPipelineRunner(
            projectRoot: workspace.projectRoot,
            extraEnvironment: offlineModelEnvironment(workspace: workspace),
            workspaceTrust: .trusted
        )
        let result = try? await runner.run(
            pipeline: Self.sessionProbePipeline,
            timeout: 60
        )
        guard result == "session-new-ok" else {
            return .fail(
                .sessionNewFailed,
                "the ACP handshake did not complete: the probe pipeline returned "
                    + (result.map { "\"\($0)\"" } ?? "no result")
                    + " instead of \"session-new-ok\""
            )
        }
        return .pass("ACP initialize and session/new completed against the bundled runtime")
    }

    // MARK: - Stage 5: first turn

    /// Run the first agent turn through the same runner the IDE's agent loop
    /// drives, with the model replayed from a fixture.
    ///
    /// Success requires natural completion and a file on disk. A recorded
    /// `tool_call` proves the replayed model asked for a tool; only the artifact
    /// proves `CoreToolExecutor` executed it and the write survived the
    /// permission and trust path.
    func probeFirstTurn(context: inout FirstRunGauntletContext) async -> StageOutcome {
        guard let workspace = context.workspace else {
            return .fail(.gauntletSetupFailed, "stage ran without a provisioned workspace")
        }
        workspace.resetArtifact()

        let recorder = FirstRunGauntletRecorder()
        let transcript = TranscriptStore()
        await runAgentTurn(
            workspace: workspace,
            fixturePath: workspace.toolCallFixturePath,
            recorder: recorder,
            transcriptStore: transcript,
            verifyCommand: workspace.artifactVerifyCommand,
            task: "Create the gauntlet artifact file exactly as instructed."
        )

        let outcome = firstTurnOutcome(workspace: workspace, recorder: recorder, transcript: transcript)
        guard outcome.status == .passed else { return outcome }
        if let reason = ProcessInfo.processInfo.environment["FIRST_RUN_GAUNTLET_IDE_RUNTIME_SKIP"], !reason.isEmpty {
            var facts = outcome.facts
            facts["ide_runtime_probe"] = "skipped: \(reason)"
            return .pass(outcome.detail + "; the IDE runtime probe was skipped: \(reason)", facts: facts)
        }
        let ideOutcome = await probeIDERuntimeTurn(workspace: workspace)
        guard ideOutcome.status == .passed else { return ideOutcome }
        if let failure = await probeIDEContinuation(workspace: workspace) { return failure }
        return .pass(
            outcome.detail + "; the IDE runtime rewrote a symbol, ran a build and a same-conversation follow-up",
            facts: outcome.facts.merging(ideOutcome.facts) { first, _ in first }
        )
    }

    func firstTurnOutcome(
        workspace: FirstRunGauntletWorkspace,
        recorder: FirstRunGauntletRecorder,
        transcript: TranscriptStore
    ) -> StageOutcome {
        let transcribedToolCalls = transcript.entries.compactMap { entry -> String? in
            guard case .toolCall(let call) = entry else { return nil }
            return call.name
        }
        var facts: [String: String] = [
            "tool_calls_transcribed": String(transcribedToolCalls.count),
            "tool_names": transcribedToolCalls.joined(separator: ","),
            "iterations": String(recorder.iterations),
            "completed": String(recorder.didComplete),
            "canceled": String(recorder.didCancel)
        ]
        facts["pipeline_input_keys"] = Self.jsonFact(recorder.pipelineInputKeys)
        facts["completion_accepted"] = Self.jsonFact(recorder.completionAccepted)

        // The trust denial arrives as a tool RESULT, not as a delegate failure,
        // so the transcript is the only place it reliably shows up. Checked
        // before the artifact, because without it the visible symptom is a
        // mutating tool that changed nothing — which reads as a broken model or
        // a broken tool rather than a missing trust grant (bc#6599).
        if recorder.sawWorkspaceTrustDenial || Self.transcriptShowsTrustDenial(transcript) {
            return .fail(
                .workspaceUntrusted,
                "the turn's tools were refused by the untrusted-workspace rule, so the artifact was "
                    + "never written; this is a trust-ledger problem, not a model or tool failure",
                facts: facts
            )
        }

        // The artifact is the ground truth and is checked first. Tool-call
        // events are reporting, and reporting can be wrong in either direction:
        // an event with no file would be a tool that did not really run, and a
        // file with no event would be a gap in the event route, not a failed
        // turn. Gating on the observable effect keeps the stage honest about
        // which of those it found.
        let artifactWritten = workspace.artifactWasCreated()
        facts["artifact_written"] = String(artifactWritten)

        if !artifactWritten {
            facts["expected_artifact"] = workspace.expectedArtifactPath
            let explanation = recorder.explanations.first.map { ": \($0.prefix(300))" } ?? ""
            if transcribedToolCalls.isEmpty {
                facts["failure_count"] = String(recorder.failures.count)
                return .fail(
                    .turnProducedNoToolCall,
                    "the first turn executed no tool call and wrote no artifact\(explanation)",
                    facts: facts
                )
            }
            return .fail(
                .turnToolCallHadNoEffect,
                "the turn called \(transcribedToolCalls.joined(separator: ", ")) but the workspace "
                    + "artifact was never written\(explanation)",
                facts: facts
            )
        }

        if transcribedToolCalls.isEmpty {
            return .fail(
                .turnProducedNoToolCall,
                "the workspace artifact was written but no tool call reached the transcript, so a "
                    + "host rendering the transcript would show this successful turn as idle",
                facts: facts
            )
        }

        if !recorder.failures.isEmpty {
            facts["failure_count"] = String(recorder.failures.count)
            return .fail(
                .turnFailed,
                "the turn wrote its artifact but still reported a failure: "
                    + String(recorder.failures.joined(separator: " | ").prefix(300)),
                facts: facts
            )
        }

        guard recorder.didComplete && !recorder.didCancel else {
            return .fail(
                .turnDidNotFinish,
                "the first turn wrote its artifact but did not complete naturally "
                    + "(completed: \(recorder.didComplete), canceled: \(recorder.didCancel))",
                facts: facts
            )
        }

        if let failure = sessionInputFailure(recorder: recorder, facts: facts) { return failure }

        return .pass(
            "first turn completed offline and CoreToolExecutor wrote the workspace artifact "
                + "(\(transcribedToolCalls.count) tool call(s): "
                + "\(transcribedToolCalls.joined(separator: ", ")))",
            facts: facts
        )
    }

    private func sessionInputFailure(
        recorder: FirstRunGauntletRecorder, facts: [String: String]
    ) -> StageOutcome? {
        let missing = AgentSettings.pipelineInputKeys.subtracting(recorder.pipelineInputKeys ?? []).sorted()
        guard recorder.pipelineInputKeys != nil && missing.isEmpty else {
            return .fail(
                .pipelineInputNotDelivered,
                "the session did not receive agent setting(s): \(missing.joined(separator: ", "))",
                facts: facts
            )
        }
        guard recorder.completionAccepted == true else {
            return .fail(
                .completionDecisionNotObserved,
                "the completion receipt did not confirm that the gate accepted the turn",
                facts: facts
            )
        }
        return nil
    }

    private static func jsonFact<T: Encodable>(_ value: T?) -> String {
        guard let value, let data = try? JSONEncoder().encode(value),
              let json = String(data: data, encoding: .utf8) else { return "unmeasured" }
        return json
    }

    // MARK: - Stage 6: typed failure surfacing

    /// Break a run on purpose and require the product to say why.
    ///
    /// The induced fault is a fixture path that does not exist, which the replay
    /// loader raises on before the first model call. The assertion is not that
    /// the run failed — it is that the failure arrived carrying a cause a person
    /// could act on, rather than the bare "unknown"/"exception" shape that sent
    /// the real cause to stderr and left the user with nothing.
    func probeTypedFailureSurfacing(context: inout FirstRunGauntletContext) async -> StageOutcome {
        guard let workspace = context.workspace else {
            return .fail(.gauntletSetupFailed, "stage ran without a provisioned workspace")
        }
        workspace.resetArtifact()

        let recorder = FirstRunGauntletRecorder()
        await runAgentTurn(
            workspace: workspace,
            fixturePath: workspace.missingFixturePath,
            recorder: recorder,
            task: "This turn is expected to fail; the gauntlet is reading how it reports."
        )

        // Only failures count as an explanation here, not warnings. A healthy
        // turn emits warnings routinely, so accepting them would let this stage
        // pass on a run that never broke — and it would pass loudest exactly
        // when the induced fault silently failed to fire.
        let failures = recorder.failures.filter { !$0.isEmpty }
        var facts: [String: String] = [
            "induced_fault": "missing_llm_mock_fixture",
            "failure_count": String(failures.count),
            "warning_count": String(recorder.warnings.count),
            "artifact_written": String(workspace.artifactWasCreated())
        ]

        // The fault must actually have fired. A turn that completed normally
        // means the fixture path never reached the pipeline, so whatever this
        // stage read afterwards says nothing about failure reporting.
        if failures.isEmpty && recorder.didComplete {
            return .fail(
                .inducedFaultDidNotFire,
                "the run that was supposed to break on a missing replay fixture completed "
                    + "normally, so this stage could not observe how a failure is reported",
                facts: facts
            )
        }

        guard let explanation = failures.first else {
            return .fail(
                .failureCauseAbsent,
                "a run broken on purpose reported no cause at all through the host delegate; "
                    + "the real reason reached only stderr",
                facts: facts
            )
        }
        facts["explanation"] = String(explanation.prefix(200))

        // The explanation has to be about the fault that was induced. A typed
        // message about something else would pass a substring check while
        // telling the user nothing about what actually broke.
        guard explanation.contains(Self.inducedFaultMarker) else {
            return .fail(
                .failureCauseUntyped,
                "the broken run reported \"\(explanation.prefix(120))\", which does not name the "
                    + "fault that was induced (\(Self.inducedFaultMarker))",
                facts: facts
            )
        }

        if Self.isUntypedExplanation(explanation) {
            return .fail(
                .failureCauseUntyped,
                "a run broken on purpose reported \"\(explanation.prefix(120))\", which names no cause",
                facts: facts
            )
        }

        return .pass(
            "a deliberately broken run reported a named cause: \"\(explanation.prefix(120))\"",
            facts: facts
        )
    }

    /// Whether any transcribed tool call was refused by the untrusted-workspace
    /// rule. The denial rides on the tool's own output or error, which is why
    /// it never reaches the delegate as a failure.
    static func transcriptShowsTrustDenial(_ transcript: TranscriptStore) -> Bool {
        transcript.entries.contains { entry in
            guard case .toolCall(let call) = entry else { return false }
            let haystacks = [
                call.error?.message,
                call.rawOutput.map(String.init(describing:)),
                call.audit?.summary
            ]
            return haystacks.contains { text in
                guard let text else { return false }
                return text.contains("workspace-untrusted-read-only")
                    || text.contains("Workspace is untrusted")
            }
        }
    }

    /// Whether an explanation is one of the placeholder shapes that tell the
    /// user nothing. Kept as an explicit list so a new placeholder has to be
    /// added deliberately rather than passing by default.
    static func isUntypedExplanation(_ message: String) -> Bool {
        let normalized = message.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return true }
        let placeholders = [
            "unknown",
            "unknown error",
            "exception",
            "unknown: exception",
            "agent stopped (unknown): exception",
            "an error occurred",
            "error",
            "failed"
        ]
        if placeholders.contains(normalized) { return true }
        return normalized.hasPrefix("agent stopped (unknown)")
    }

    // MARK: - Stage 7: live provider turn

    /// Take one turn against a real provider.
    ///
    /// Hosted routes require an explicit live opt-in and a credential grant.
    /// An explicitly selected keyless local route runs for free; its credential
    /// stage establishes that a grant is not required, not that inference passed.
    ///
    /// The assertion is deliberately weak — that a reply came back at all. A
    /// live provider is not deterministic, so anything stronger would be a
    /// flaky gate pretending to be a quality measure. Judging the content of a
    /// model's answer belongs to the eval meter stick, not to a preflight.
    func probeLiveProviderTurn(context: inout FirstRunGauntletContext) async -> StageOutcome {
        guard liveProviderSmokeRequested else {
            return .skip(
                .notRequested,
                "pass --live to take one real-provider turn; it is off by default because it spends"
            )
        }
        guard let workspace = context.workspace else {
            return .fail(.gauntletSetupFailed, "stage ran without a provisioned workspace")
        }

        let resolution: (model: ProviderRegistry.ResolvedModel?, facts: [String: String])
        do {
            resolution = try await resolveLiveModel(context: context)
        } catch {
            return .fail(.liveProviderUnavailable, "model selection failed: \(error.localizedDescription)")
        }
        guard let model = resolution.model else {
            return .fail(
                .liveProviderUnavailable,
                "no model is available for a live turn\(options.provider.map { " (requested \($0))" } ?? "")",
                facts: resolution.facts
            )
        }

        if let mismatch = liveRouteMismatch(provider: model.provider, context: context) {
            return mismatch
        }

        workspace.resetArtifact()
        let recorder = FirstRunGauntletRecorder()
        let transcript = TranscriptStore()
        await runAgentTurn(
            workspace: workspace,
            fixturePath: nil,
            provider: model.provider,
            modelID: model.modelID,
            recorder: recorder,
            transcriptStore: transcript,
            credentialEnvironment: liveCredentialEnvironment(context: context),
            task: "Reply with the single word: ready. Do not use any tools."
        )

        return liveTurnOutcome(model: model, context: context, recorder: recorder, transcript: transcript, resolutionFacts: resolution.facts)
    }

    private func liveTurnOutcome(
        model: ProviderRegistry.ResolvedModel, context: FirstRunGauntletContext,
        recorder: FirstRunGauntletRecorder, transcript: TranscriptStore,
        resolutionFacts: [String: String]
    ) -> StageOutcome {
        var facts: [String: String] = [
            "live_provider": model.provider,
            "live_model": model.modelID,
            "requested_provider": options.provider ?? "",
            "granted_providers": context.grantedProviders?.sorted().joined(separator: ",") ?? "",
            "iterations": String(recorder.iterations),
            "tool_calls_transcribed": String(
                transcript.entries.reduce(0) { count, entry in
                    guard case .toolCall = entry else { return count }
                    return count + 1
                }
            )
        ].merging(resolutionFacts) { _, resolved in resolved }

        if let failure = recorder.failures.first {
            return .fail(
                .turnFailed,
                "the live turn against \(model.provider)/\(model.modelID) failed: "
                    + String(failure.prefix(300)),
                facts: facts
            )
        }
        guard recorder.didComplete else {
            return .fail(
                .liveTurnDidNotFinish,
                "the live turn against \(model.provider)/\(model.modelID) neither completed nor "
                    + "reported a failure",
                facts: facts
            )
        }

        // Completing is not the same as answering. Assert some assistant text
        // actually came back, or a provider that returned an empty body would
        // read as a healthy round trip.
        let replyLength = transcript.entries.reduce(0) { total, entry in
            guard case .assistantText(let assistant) = entry else { return total }
            return total + assistant.text.trimmingCharacters(in: .whitespacesAndNewlines).count
        }
        facts["reply_characters"] = String(replyLength)
        guard replyLength > 0 else {
            return .fail(
                .liveTurnProducedNoReply,
                "the live turn against \(model.provider)/\(model.modelID) completed without any "
                    + "assistant text, so nothing came back from the provider",
                facts: facts
            )
        }

        return .pass(
            "live turn against \(model.provider)/\(model.modelID) returned "
                + "\(replyLength) characters of assistant text",
            facts: facts
        )
    }

    /// Hosted routes use the catalog default. Explicit local routes select from
    /// Harn's observed inventory through the same registry policy as the IDE.
    /// Route check before spend. The credential stage recorded which providers
    /// hold a grant; a live turn against any other provider would either fail
    /// on auth or ride whatever key the launching shell happened to export,
    /// which is the silent narrowing bc#7623 reports. A `nil` set means the
    /// stage skipped (keychain disabled, nothing discoverable); the turn then
    /// fails on its own terms and says so.
    private func liveRouteMismatch(provider: String, context: FirstRunGauntletContext) -> StageOutcome? {
        if ProviderRegistry.shared.provider(named: provider)?.requiresAPIKey == false { return nil }
        guard let granted = context.grantedProviders, !granted.contains(provider) else { return nil }
        let route: String = options.provider.map { " (requested \($0))" } ?? " (catalog default)"
        let grantedNames: String = granted.isEmpty ? "no provider" : granted.sorted().joined(separator: ", ")
        return .fail(
            .liveProviderCredentialNotGranted,
            "the live turn would route to \(provider)\(route), but the credential stage granted "
                + "\(grantedNames); pass --provider <granted> or supply that provider's key",
            facts: [
                "requested_provider": options.provider ?? "",
                "resolved_provider": provider,
                "granted_providers": granted.sorted().joined(separator: ",")
            ]
        )
    }

    private func resolveLiveModel(
        context: FirstRunGauntletContext
    ) async throws -> (model: ProviderRegistry.ResolvedModel?, facts: [String: String]) {
        let registry = ProviderRegistry.shared
        if let provider = keylessLocalProvider(registry: registry) {
            guard let binary = context.harnBinaryPath else {
                return (nil, ["local_readiness": "unmeasured", "reason": "harn_binary_absent"])
            }
            let result = FirstRunGauntletCommand.run(
                executable: binary,
                arguments: ["provider", "ready", provider.name, "--json"],
                timeoutSeconds: 30
            )
            guard result.succeeded,
                  let readiness = try? JSONDecoder().decode(
                    FirstRunGauntletLocalReadiness.self, from: Data(result.output.utf8)
                  ) else {
                return (nil, [
                    "local_readiness": "failed",
                    "readiness_exit_code": String(result.exitCode),
                    "readiness_timed_out": String(result.timedOut)
                ])
            }
            let model = try await Self.installedLocalModel(provider: provider.name, readiness: readiness, registry: registry)
            return (model, [
                "local_readiness": readiness.status,
                "readiness_provider": readiness.provider,
                "served_model_count": String(readiness.servedModels.count),
                "selected_model_observed": String(model != nil)
            ])
        }
        if let requested = options.provider?.trimmingCharacters(in: .whitespacesAndNewlines),
           !requested.isEmpty {
            if let modelID = registry.qcDefaultModel(provider: requested) {
                return (ProviderRegistry.ResolvedModel(modelID: modelID, provider: requested, alias: nil, toolFormat: nil), [:])
            }
            return (nil, [:])
        }
        // The host core owns fallback as part of the catalog-default policy.
        return (try await registry.defaultModel(for: .catalog), [:])
    }

    // MARK: - Shared turn driver

    /// Drive one turn through `AgentPipelineRunner` — the BurinCore seam the
    /// IDE's agent loop re-implements — with the model replayed offline.
    private func runAgentTurn(
        workspace: FirstRunGauntletWorkspace,
        fixturePath: String?,
        provider: String = FirstRunGauntlet.offlineProvider,
        modelID: String = FirstRunGauntlet.offlineModelID,
        recorder: FirstRunGauntletRecorder,
        transcriptStore: TranscriptStore? = nil,
        credentialEnvironment: [String: String] = [:],
        verifyCommand: String? = nil,
        task: String
    ) async {
        var environment = baseTurnEnvironment(workspace: workspace)
        if let fixturePath {
            // Replayed: pin Harn's mock provider and hand it the document.
            environment["HARN_LLM_PROVIDER"] = Self.offlineProvider
            environment["HARN_LLM_MODEL"] = Self.offlineModelID
            environment["BURIN_LLM_MOCK_PATH"] = fixturePath
        } else {
            environment["HARN_LLM_PROVIDER"] = provider
            environment["HARN_LLM_MODEL"] = modelID
            // Only opaque references cross the child-process boundary. The
            // credential stage owns their lifetime and cleans them up after
            // the live stage finishes.
            environment.merge(credentialEnvironment) { _, projected in projected }
        }

        let config = AgentPipelineConfig(
            selectedModelId: modelID,
            selectedProvider: provider,
            maxDurationSeconds: options.turnTimeoutSeconds,
            enableReflection: false,
            verifyCommand: verifyCommand,
            approvalMode: .auto,
            pipelineName: "mode/auto",
            harnBinaryPath: options.harnBinaryPath,
            extraEnvironment: environment
        )

        let agentEnvironment = MinimalAgentEnvironment(projectRoot: workspace.projectRoot)
        agentEnvironment.toolExecutor = CoreToolExecutor(projectRoot: workspace.projectRoot)
        agentEnvironment.agentMode = .agent
        agentEnvironment.hasProjectOpen = true

        let runner = AgentPipelineRunner(
            config: config,
            environment: agentEnvironment,
            delegate: recorder
        )
        // Canonical `tool_call` events reach a host only through an attached
        // transcript store — the same one the IDE's agent sidebar renders. A
        // runner left with `transcriptStore` nil executes tools normally and
        // reports none of them.
        runner.transcriptStore = transcriptStore
        await runner.run(task: task)
        recorder.recordSessionInput(keys: runner.lastPipelineInputKeys, receipt: runner.lastCompletionReceipt)
    }

    /// Environment shared by every turn, replayed or live. The model selection
    /// is layered on top by the caller, because that is the one thing the two
    /// differ on.
    ///
    /// Keep state and TUI configuration in the scratch workspace; disable the
    /// response cache so this run measures its own model call.
    func baseTurnEnvironment(workspace: FirstRunGauntletWorkspace) -> [String: String] {
        [
            "BURIN_HOME": workspace.burinHome,
            "BURIN_TUI_CONFIG_DIR": workspace.burinHome,
            "BURIN_CACHE_DISABLE": "1",
            "HARN_EVENT_LOG_BACKEND": "file",
            "HARN_EVENT_LOG_DIR": (workspace.projectRoot as NSString).appendingPathComponent(".harn/events"),
            "NO_COLOR": "1"
        ]
    }

    /// The replayed selection, used wherever a stage only needs a session and
    /// not a real model. `HARN_LLM_PROVIDER=mock` routes to Harn's replay
    /// provider; `BURIN_LLM_MOCK_PATH` supplies the document.
    private func offlineModelEnvironment(workspace: FirstRunGauntletWorkspace) -> [String: String] {
        var environment = baseTurnEnvironment(workspace: workspace)
        environment["HARN_LLM_PROVIDER"] = Self.offlineProvider
        environment["HARN_LLM_MODEL"] = Self.offlineModelID
        return environment
    }

    static let offlineProvider = "mock"
    static let offlineModelID = "mock-model"
    /// Bundled probe pipeline. Running a *bundled* pipeline rather than a
    /// temporary file is the point: it puts runtime package staging and
    /// bundled-pipeline resolution on the same path a real turn takes.
    static let sessionProbePipeline = "infra/first-run-probe"
    /// The string the induced fault must put in the failure message. Raised by
    /// `lib/runtime/llm-mock-fixtures.harn` when the replay document is
    /// unreadable, which is the fault `typedFailureSurfacing` induces.
    static let inducedFaultMarker = "LLM_MOCK_FIXTURE"
}
