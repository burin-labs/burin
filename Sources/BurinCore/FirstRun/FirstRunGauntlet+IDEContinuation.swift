import Foundation

extension FirstRunGauntlet {
    /// Two tasks in one conversation, on the same warm process the IDE keeps.
    /// The first command and the second edit must both reach disk; a reply or
    /// a session identifier alone cannot establish that the follow-up ran.
    func probeIDEContinuation(workspace: FirstRunGauntletWorkspace) async -> StageOutcome? {
        await Self.runIDEContinuation(
            projectRoot: workspace.projectRoot, environment: baseTurnEnvironment(workspace: workspace),
            timeout: options.turnTimeoutSeconds
        )
    }

    @MainActor
    private static func runIDEContinuation(
        projectRoot: String, environment: [String: String], timeout: Double
    ) async -> StageOutcome? {
        let runID = UUID().uuidString.lowercased()
        let commandName = "gauntlet-command-\(runID).txt"
        let editName = "gauntlet-edit-\(runID).txt"
        let fixturePath = (projectRoot as NSString).appendingPathComponent(".gauntlet-fixtures/continuation-\(runID).jsonl")
        let commandPath = (projectRoot as NSString).appendingPathComponent(commandName)
        let editPath = (projectRoot as NSString).appendingPathComponent(editName)
        defer {
            try? FileManager.default.removeItem(atPath: fixturePath)
            try? FileManager.default.removeItem(atPath: commandPath)
            try? FileManager.default.removeItem(atPath: editPath)
        }

        let pinnedHarn = ProcessInfo.processInfo.environment["BURIN_HARN_BINARY"]
        unsetenv("BURIN_HARN_BINARY")
        defer { if let pinnedHarn { setenv("BURIN_HARN_BINARY", pinnedHarn, 1) } }
        guard let launcher = HarnVMBridge.findRuntimeLauncher(config: HarnVMConfig()), launcher.kind == .burin,
              let pipeline = HarnVMBridge.resolvePipeline(
                named: "mode/auto", projectRoot: projectRoot, workspaceTrust: .trusted
              ) else {
            return .fail(.ideRuntimeUnresolved, "the IDE runtime could not resolve for the follow-up probe")
        }
        var turnEnvironment = environment
        turnEnvironment["HARN_LLM_PROVIDER"] = Self.offlineProvider
        turnEnvironment["HARN_LLM_MODEL"] = Self.offlineModelID
        turnEnvironment["BURIN_LLM_MOCK_PATH"] = fixturePath
        let variables = HarnVMBridge.runtimeEnvironment(projectRoot: projectRoot, baseEnvironment: turnEnvironment)
        let config = HarnVMConfig(
            timeoutSeconds: timeout, extraEnvironment: variables,
            sessionEnvironmentPolicy: .granting(environmentVariables: variables.keys),
            tracksWorkspaceCheckpoints: true
        )
        let runtime = HarnWorkspaceRuntime()
        defer { runtime.retire() }
        let harness = IDEContinuationHarness(
            runtime: runtime, launcher: launcher, config: config, pipeline: pipeline,
            projectRoot: projectRoot, timeout: timeout
        )

        do {
            let command = "printf 'ready\\n' > \(commandName)"
            let firstVerify = "grep -Fxq ready \(commandName)"
            try Self.writeContinuationFixture(path: fixturePath, tool: "run", arguments: ["command": command], verify: firstVerify)
            let first = try await harness.turn(task: "Run a command that writes ready.", verify: firstVerify, sessionStart: .new)
            guard first.receipt.completedNaturally, let sessionID = first.sessionID, !sessionID.isEmpty,
                  (try? String(contentsOfFile: commandPath, encoding: .utf8)) == "ready\n" else {
                return .fail(.turnFailed, "the first IDE task did not finish and write the command artifact", facts: [
                    "terminal": first.receipt.terminal?.reason ?? "unreported",
                    "command_artifact": String(FileManager.default.fileExists(atPath: commandPath))
                ])
            }

            let secondVerify = "grep -Fxq edited \(editName)"
            try Self.writeContinuationFixture(
                path: fixturePath, tool: "edit",
                arguments: ["action": "create", "path": editName, "content": "edited\n", "overwrite": false],
                verify: secondVerify
            )
            let second = try await harness.turn(task: "Create the follow-up edit.", verify: secondVerify, sessionStart: .resume(sessionID))
            guard first.turn === second.turn, second.sessionID == sessionID, second.receipt.completedNaturally,
                  second.completion?.completion == .complete, second.completion?.workLanded == true,
                  (try? String(contentsOfFile: editPath, encoding: .utf8)) == "edited\n" else {
                return .fail(.turnFailed, "the IDE follow-up did not finish its edit on the same warm conversation", facts: [
                    "terminal": second.receipt.terminal?.reason ?? "unreported",
                    "same_runtime": String(first.turn === second.turn),
                    "same_session": String(second.sessionID == sessionID),
                    "completion": second.completion?.completion.rawValue ?? "unreported",
                    "edit_artifact": String(FileManager.default.fileExists(atPath: editPath))
                ])
            }
            return nil
        } catch {
            return .fail(.turnFailed, "the IDE follow-up probe failed: \(error.localizedDescription)")
        }
    }

    private static func writeContinuationFixture(path: String, tool: String, arguments: [String: Any], verify: String) throws {
        let entries: [[String: Any]] = [
            ["schemaVersion": 1, "strictScopes": false],
            ["id": "auxiliary", "scope": "default", "consume": "sticky", "match": "*", "text": "ok"]
            ] + FirstRunGauntletWorkspace.completionJudgeRows + [
            ["id": "work", "scope": "agent.main", "consume": "once", "match": "*", "text": "Working.",
             "tool_calls": [["name": tool, "arguments": arguments]]],
            ["id": "verify", "scope": "agent.main", "consume": "once", "match": "*", "text": "Checking.",
             "tool_calls": [["name": "run", "arguments": ["command": verify]]]],
            ["id": "done", "scope": "agent.main", "consume": "sticky", "match": "*", "text": "Finished.\n\n##DONE##"]
        ]
        let lines = try entries.map { entry in
            let data = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])
            guard let line = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
            return line
        }
        try lines.joined(separator: "\n").appending("\n").write(toFile: path, atomically: true, encoding: .utf8)
    }
}

@MainActor
private struct IDEContinuationHarness {
    struct Result {
        let receipt: HarnAgentTurn.Receipt
        let sessionID: String?
        let turn: HarnAgentTurn
        let completion: HarnCompletionReceiptVerdict?
    }

    let runtime: HarnWorkspaceRuntime
    let launcher: HarnRuntimeLauncher
    let config: HarnVMConfig
    let pipeline: String
    let projectRoot: String
    let timeout: Double

    func turn(task: String, verify: String, sessionStart: HarnSessionStart) async throws -> Result {
        let agentConfig = AgentPipelineConfig(
            selectedModelId: FirstRunGauntlet.offlineModelID, selectedProvider: FirstRunGauntlet.offlineProvider,
            maxDurationSeconds: timeout, enableReflection: false,
            verifyCommand: verify, approvalMode: .auto, pipelineName: "mode/auto"
        )
        let environment = MinimalAgentEnvironment(projectRoot: projectRoot)
        environment.toolExecutor = CoreToolExecutor(projectRoot: projectRoot)
        environment.agentMode = .agent
        environment.hasProjectOpen = true
        let recorder = FirstRunGauntletRecorder()
        let runner = AgentPipelineRunner(config: agentConfig, environment: environment, delegate: recorder)
        let context = AgentContext(projectRoot: projectRoot, task: task, config: agentConfig)
        context.hostCallbacks = runner.makeBaseHostCallbacks(task: task, environment: environment)
        let lease = try await runtime.acquire(
            launcher: launcher, config: config, pipelinePath: pipeline, projectRoot: projectRoot, mode: "agent"
        )
        defer { runtime.release(lease) }
        let host = HarnHostServer(
            context: context, environment: environment, delegate: recorder,
            pipelineBridge: HarnPipelineBridge(agentDelegate: recorder, startTime: Date())
        )
        let transcript = TranscriptStore()
        host.transcriptStore = transcript
        host.attach(to: lease.turn.bridge)
        let receipt = try await lease.turn.run(.init(
            pipelinePath: pipeline, task: task, projectRoot: projectRoot,
            sessionStart: sessionStart, agentMode: "agent"
        ))
        withExtendedLifetime((host, runner)) {}
        return Result(receipt: receipt, sessionID: lease.turn.bridge.sessionId, turn: lease.turn,
                      completion: host.latestCompletionReceipt)
    }
}
