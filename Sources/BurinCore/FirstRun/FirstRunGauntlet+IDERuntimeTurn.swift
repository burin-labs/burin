import Foundation

extension FirstRunGauntlet {
    /// One replayed turn on the IDE's own runtime: the launcher
    /// `findRuntimeLauncher` picks and a `HarnWorkspaceRuntime` lease, as
    /// `ConversationManager` drives it. `AgentPipelineRunner` always launches
    /// bare Harn, which hosts commands differently, so the first turn alone
    /// missed a host that could not start any shell command (#11554).
    ///
    /// The turn runs an ordinary build that writes into the workspace, then
    /// checks its output. Only a spawned, sandboxed child can write that file.
    func probeIDERuntimeTurn(workspace: FirstRunGauntletWorkspace) async -> StageOutcome {
        do {
            try workspace.resetNativeASTSource()
        } catch {
            return .fail(.gauntletSetupFailed, "could not seed the native AST probe: \(error.localizedDescription)")
        }
        var environment = baseTurnEnvironment(workspace: workspace)
        environment["HARN_LLM_PROVIDER"] = Self.offlineProvider
        environment["HARN_LLM_MODEL"] = Self.offlineModelID
        environment["BURIN_LLM_MOCK_PATH"] = workspace.ideRuntimeFixturePath
        let turn = await Self.runIDERuntimeTurn(
            projectRoot: workspace.projectRoot, environment: environment,
            verifyCommand: workspace.buildVerifyCommand, timeoutSeconds: options.turnTimeoutSeconds
        )
        switch turn {
        case .runtimeUnresolved:
            return .fail(
                .ideRuntimeUnresolved,
                "the IDE's bundled runtime did not resolve; build it and set "
                    + "\(HarnVMBridge.burinRuntimeOverrideEnv), or bundle it with the app"
            )
        case .pipelineUnresolved:
            return .fail(.entryPipelineUnresolved, "mode/auto did not resolve for the IDE runtime turn")
        case .threw(let message):
            return .fail(.turnFailed, "the IDE runtime turn failed: \(message)")
        case .ran(let runtime, let completedNaturally, let commandResults):
            let built = workspace.buildArtifactWasCreated()
            let edited = workspace.nativeASTEditWasApplied()
            let facts = [
                "ide_runtime": runtime,
                "native_ast_edit_applied": String(edited),
                "build_artifact_written": String(built),
                "completed_naturally": String(completedNaturally),
                "build_command_result": commandResults.first ?? "untranscribed"
            ]
            guard edited else {
                return .fail(
                    .turnToolCallHadNoEffect,
                    "the IDE runtime did not replace gauntlet_value while preserving its neighboring symbol",
                    facts: facts
                )
            }
            guard built else {
                return .fail(
                    .ordinaryCommandDidNotRun,
                    "on the IDE runtime, the build command (`\(workspace.buildCommand)`) never wrote "
                        + (workspace.buildArtifactPath as NSString).lastPathComponent
                        + (commandResults.first.map { "; the run tool reported \($0.prefix(400))" } ?? "; no run result was transcribed"),
                    facts: facts
                )
            }
            return .pass("the IDE runtime inspected and rewrote a symbol, then ran a build", facts: facts)
        }
    }

    enum IDERuntimeTurn: Sendable {
        case runtimeUnresolved
        case pipelineUnresolved
        case threw(String)
        /// `commandResults` are the transcribed `run` results, typed status first.
        case ran(runtime: String, completedNaturally: Bool, commandResults: [String])
    }

    @MainActor
    static func runIDERuntimeTurn(
        projectRoot: String, environment: [String: String], verifyCommand: String, timeoutSeconds: Double
    ) async -> IDERuntimeTurn {
        // The harn-binary stage pins bare Harn for the run, and an explicit
        // Harn wins runtime selection. The IDE never sets it.
        let pinnedHarn = ProcessInfo.processInfo.environment["BURIN_HARN_BINARY"]
        unsetenv("BURIN_HARN_BINARY")
        defer { if let pinnedHarn { setenv("BURIN_HARN_BINARY", pinnedHarn, 1) } }
        guard let launcher = HarnVMBridge.findRuntimeLauncher(config: HarnVMConfig()), launcher.kind == .burin else {
            return .runtimeUnresolved
        }
        guard let pipeline = HarnVMBridge.resolvePipeline(
            named: "mode/auto", projectRoot: projectRoot, workspaceTrust: .trusted
        ) else {
            return .pipelineUnresolved
        }
        let variables = HarnVMBridge.runtimeEnvironment(projectRoot: projectRoot, baseEnvironment: environment)
        let config = HarnVMConfig(
            timeoutSeconds: timeoutSeconds, extraEnvironment: variables,
            sessionEnvironmentPolicy: .granting(environmentVariables: variables.keys),
            tracksWorkspaceCheckpoints: true
        )
        let task = "Inspect .gauntlet-fixtures/native-ast.rs and replace gauntlet_value so it returns 2. "
            + "Preserve gauntlet_neighbor. Run the build and check its output."
        let agentConfig = AgentPipelineConfig(
            selectedModelId: offlineModelID, selectedProvider: offlineProvider,
            maxDurationSeconds: timeoutSeconds, enableReflection: false, verifyCommand: verifyCommand,
            approvalMode: .auto, pipelineName: "mode/auto"
        )
        let agentEnvironment = MinimalAgentEnvironment(projectRoot: projectRoot)
        agentEnvironment.toolExecutor = CoreToolExecutor(projectRoot: projectRoot)
        agentEnvironment.agentMode = .agent
        agentEnvironment.hasProjectOpen = true
        let recorder = FirstRunGauntletRecorder()
        let runner = AgentPipelineRunner(config: agentConfig, environment: agentEnvironment, delegate: recorder)
        let context = AgentContext(projectRoot: projectRoot, task: task, config: agentConfig)
        context.hostCallbacks = runner.makeBaseHostCallbacks(task: task, environment: agentEnvironment)

        let runtime = HarnWorkspaceRuntime()
        defer { runtime.retire() }
        do {
            let lease = try await runtime.acquire(
                launcher: launcher, config: config, pipelinePath: pipeline, projectRoot: projectRoot, mode: "agent"
            )
            defer { runtime.release(lease) }
            let host = HarnHostServer(
                context: context, environment: agentEnvironment, delegate: recorder,
                pipelineBridge: HarnPipelineBridge(agentDelegate: recorder, startTime: Date())
            )
            let transcript = TranscriptStore()
            host.transcriptStore = transcript
            host.attach(to: lease.turn.bridge)
            let receipt = try await lease.turn.run(.init(
                pipelinePath: pipeline, task: task, projectRoot: projectRoot, agentMode: "agent"
            ))
            withExtendedLifetime((host, runner)) {}
            return .ran(
                runtime: launcher.binaryPath, completedNaturally: receipt.completedNaturally,
                commandResults: transcript.entries.compactMap { entry in
                    guard case .toolCall(let call) = entry, call.name == "run" else { return nil }
                    let status = call.rawOutput?["data"]?["run_outcome"]?["command_status"]?.stringValue
                    return [status.map { "command_status \($0)" }, call.error?.message]
                        .compactMap { $0 }.joined(separator: ": ")
                }
            )
        } catch {
            return .threw(error.localizedDescription)
        }
    }
}
