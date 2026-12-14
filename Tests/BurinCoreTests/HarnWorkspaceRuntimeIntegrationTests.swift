import AcceptanceSupport
import XCTest
@testable import BurinCore

final class HarnWorkspaceRuntimeIntegrationTests: XCTestCase {
    override func setUpWithError() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
    }

    override func tearDown() {
        ProviderRegistry.shared.resetToBundledCatalog()
        super.tearDown()
    }

    /// A warm turn skips runtime startup and still reaches the model.
    ///
    /// The request census proves startup was skipped. Send-to-model timings
    /// remain in the printed record, but runner load can reverse their order.
    /// The 1.5 s bar in #10209 remains a separate signed-IDE claim.
    @MainActor
    func testWarmTurnSkipsStartupBeforeReachingTheModel() async throws {
        let census = try await exerciseCanonicalAgentWarmTurns()
        XCTAssertEqual(census["secondTurnInitialize"], 0)
        XCTAssertEqual(census["secondTurnProviderCatalog"], 0)
    }

    @MainActor
    private func exerciseCanonicalAgentWarmTurns() async throws -> [String: Int] {
        let selectedLauncher = try requireIDELauncher()
        let workspace = try FirstRunGauntletWorkspace(projectRoot: nil)
        defer { workspace.cleanUp() }
        let sharedTrust = try grantPrivateFixtureTrust(workspace)
        defer { sharedTrust.setTrustLevel(.untrusted, forProjectRoot: workspace.projectRoot) }
        let pipeline = try XCTUnwrap(HarnVMBridge.resolvePipeline(
            named: "mode/auto", projectRoot: workspace.projectRoot, workspaceTrust: .trusted
        ))
        let runtime = HarnWorkspaceRuntime()
        defer { runtime.retire() }
        let relaySource = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/harn-runtime-relay.py")
        let requestLog = URL(fileURLWithPath: workspace.projectRoot).appendingPathComponent("runtime-requests.jsonl")
        let variables = HarnVMBridge.runtimeEnvironment(projectRoot: workspace.projectRoot, baseEnvironment: [
            "BURIN_HOME": workspace.burinHome, "BURIN_CACHE_DISABLE": "1",
            "HARN_LLM_PROVIDER": "mock", "HARN_LLM_MODEL": "mock-model",
            "BURIN_LLM_MOCK_PATH": workspace.toolCallFixturePath, "HARN_ACP_VERBOSE": "1",
            "BURIN_RUNTIME_RELAY_TARGET": selectedLauncher.binaryPath, "BURIN_RUNTIME_RELAY_LOG": requestLog.path
        ])
        let config = HarnVMConfig(timeoutSeconds: 120, launchArgumentsPrefix: [relaySource.path], extraEnvironment: variables,
                                  sessionEnvironmentPolicy: .granting(environmentVariables: variables.keys))
        let task = "Create gauntlet-artifact.txt containing first-run-gauntlet-ok and verify its contents."
        var firstTurn: HarnAgentTurn?
        var lastTurn: HarnAgentTurn?
        var observed: [String: ModelStartObservation] = [:]
        for label in ["cold", "warm", "fresh-control"] {
            if label == "fresh-control" {
                runtime.retire()
                if let firstTurn { _ = await firstTurn.bridge.waitForExit(timeout: 5) }
            }
            workspace.resetArtifact()
            let environment = MinimalAgentEnvironment(projectRoot: workspace.projectRoot)
            environment.toolExecutor = CoreToolExecutor(projectRoot: workspace.projectRoot)
            environment.hasProjectOpen = true
            let delegate = WarmRuntimeAcceptanceDelegate()
            let agentConfig = AgentPipelineConfig(
                selectedModelId: "mock-model", selectedProvider: "mock", maxDurationSeconds: 120,
                enableReflection: false, verifyCommand: workspace.artifactVerifyCommand,
                approvalMode: .auto, pipelineName: "mode/auto"
            )
            let runner = AgentPipelineRunner(config: agentConfig, environment: environment, delegate: delegate)
            let context = AgentContext(projectRoot: workspace.projectRoot, task: task, config: agentConfig)
            context.hostCallbacks = runner.makeBaseHostCallbacks(task: task, environment: environment)
            // The person waits from sending the message, so the clock starts
            // before the runtime is acquired: a fresh process pays launch,
            // `initialize` and the provider catalog here, before any prompt.
            let sent = ProcessInfo.processInfo.systemUptime
            let lease = try await runtime.acquire(
                launcher: HarnRuntimeLauncher(kind: selectedLauncher.kind, binaryPath: "/usr/bin/python3"), config: config,
                pipelinePath: pipeline, projectRoot: workspace.projectRoot, mode: "agent"
            )
            defer { runtime.release(lease) }
            lastTurn = lease.turn
            if let firstTurn {
                XCTAssertEqual(lease.turn === firstTurn, label == "warm")
            }
            firstTurn = firstTurn ?? lease.turn
            let host = HarnHostServer(
                context: context, environment: environment, delegate: delegate,
                pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
            )
            host.attach(to: lease.turn.bridge)
            let observation = captureModelStart(on: lease.turn.bridge)
            observation.withLock { $0.sent = sent; $0.acquired = ProcessInfo.processInfo.systemUptime }
            let steering = try installSteering(on: lease.turn.bridge, observation: observation, enabled: label == "warm")
            let receipt = try await lease.turn.run(.init(
                pipelinePath: pipeline, task: task, projectRoot: workspace.projectRoot, agentMode: "agent",
                onPromptDispatched: { observation.withLock { $0.dispatched = ProcessInfo.processInfo.systemUptime } }
            ))
            XCTAssertTrue(receipt.completedNaturally)
            XCTAssertTrue(workspace.artifactWasCreated(),
                          "the real tool executor must run on each turn: \(delegate.toolErrors.withLock { $0 })")
            if label == "warm" {
                try await Self.verifySteering(steering, delegate: delegate, observation: observation)
            }
            observed[label] = observation.withLock { $0 }
            withExtendedLifetime((host, runner)) {}
        }
        let census = try recordMeasurement(launcher: selectedLauncher, observed: observed, requestLog: requestLog)
        runtime.retire()
        if let lastTurn { _ = await lastTurn.bridge.waitForExit(timeout: 5) }
        return census
    }

    private func grantPrivateFixtureTrust(_ workspace: FirstRunGauntletWorkspace) throws -> WorkspaceTrustStore {
        let store = WorkspaceTrustStore.shared
        let sandboxHome = BurinPlatformPaths.testProcessSandboxDirectory(
            temporaryDirectory: NSTemporaryDirectory(), processIdentifier: ProcessInfo.processInfo.processIdentifier
        )
        let permittedPaths = [sandboxHome, workspace.burinHome].map {
            URL(fileURLWithPath: $0).appendingPathComponent("workspace-trust.json")
                .resolvingSymlinksInPath().standardizedFileURL.path
        }
        let boundPath = URL(fileURLWithPath: store.path).resolvingSymlinksInPath().standardizedFileURL.path
        _ = try XCTUnwrap(permittedPaths.first { $0 == boundPath },
            "the runtime acceptance probe must use a private fixture trust store: \(boundPath)")
        // Earlier host tests can bind the shared owner to the process sandbox.
        store.setTrustLevel(.trusted, forProjectRoot: workspace.projectRoot)
        XCTAssertTrue(workspace.sharedTrustStoreBinding().seesGrant)
        return store
    }

    private static func verifySteering(
        _ steering: MutexBox<(attempted: Bool, delivery: Task<PromptDeliveryOutcome, Error>?)>,
        delegate: WarmRuntimeAcceptanceDelegate, observation: MutexBox<ModelStartObservation>
    ) async throws {
        let delivery = try XCTUnwrap(steering.withLock { $0.delivery }, "steer must reach the live runtime")
        let outcome = try await delivery.value
        let messageID = try XCTUnwrap(outcome.insertedMessageId,
                                      "the steer request must answer with its messageId once inserted")
        XCTAssertTrue(delegate.delivered.withLock { $0.contains(messageID) },
                      "a queued acknowledgement alone does not prove the steer was consumed")
        let deliveredAt = try XCTUnwrap(delegate.deliveredAt.withLock { $0 })
        XCTAssertTrue(observation.withLock { $0.modelStarts.contains { $0 > deliveredAt } },
                      "the agent must resume a model call after consuming the steer")
    }

    private func measuredGap(_ observed: ModelStartObservation, phase: String) throws -> TimeInterval {
        _ = try XCTUnwrap(observed.dispatched)
        let start = try XCTUnwrap(observed.sent)
        let model = try XCTUnwrap(observed.firstModel,
                                 "the canonical agent must reach a model call; event census: \(observed.events)")
        XCTAssertEqual(observed.preparation, phase == "warm" ? "hit" : "miss")
        return model - start
    }

    /// Checks every turn reached a model, prints the timing record, and returns
    /// the request census for the warm-turn startup assertions.
    private func recordMeasurement(
        launcher: HarnRuntimeLauncher, observed: [String: ModelStartObservation], requestLog: URL
    ) throws -> [String: Int] {
        let census = try verifyRuntimeRequests(at: requestLog)
        var gaps: [String: TimeInterval] = [:]
        for (label, observation) in observed {
            gaps[label] = try measuredGap(observation, phase: label)
        }
        let reduction = try XCTUnwrap(gaps["fresh-control"]) - XCTUnwrap(gaps["warm"])
        let phases = observed.mapValues(\.phases)
        let evidence: [String: Any] = [
            "schemaVersion": 1, "launcherKind": launcher.kind.rawValue,
            "runtimeBinary": launcher.binaryPath, "sendToModelSeconds": gaps, "phaseSeconds": phases,
            "freshProcessMinusWarmSeconds": reduction,
            "executedTurns": gaps.count, "startupCensus": census
        ]
        let encoded = try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys])
        let json = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        // Written to stderr, not logged: on macOS a logger line reaches only the
        // unified log, so the measurement never appeared in the test output.
        FileHandle.standardError.write(Data("BURIN_WARM_RUNTIME_ACCEPTANCE \(json)\n".utf8))
        return census
    }

    private static let steerText = "warm-runtime-steering-marker: continue creating and verifying the requested file."

    private func installSteering(
        on bridge: HarnVMBridge, observation: MutexBox<ModelStartObservation>, enabled: Bool
    ) throws -> MutexBox<(attempted: Bool, delivery: Task<PromptDeliveryOutcome, Error>?)> {
        let steering = MutexBox(initialState: (attempted: false, delivery: Optional<Task<PromptDeliveryOutcome, Error>>.none))
        let downstream = try XCTUnwrap(bridge.onRequest)
        bridge.onRequest = { request in
            let reachedModel = observation.withLock { $0.firstModel != nil }
            let shouldSteer = steering.withLock { state in
                guard enabled, reachedModel, !state.attempted else { return false }
                state.attempted = true
                return true
            }
            if shouldSteer {
                // The steer answers only once inserted after this tool batch,
                // so the callback must not wait for it.
                let delivery = Task { try await bridge.deliverUserMessage(Self.steerText) }
                steering.withLock { $0.delivery = delivery }
            }
            return try await downstream(request)
        }
        return steering
    }

    private func captureModelStart(on bridge: HarnVMBridge) -> MutexBox<ModelStartObservation> {
        let observation = MutexBox(initialState: ModelStartObservation())
        let downstream = bridge.onNotification
        bridge.onNotification = { method, params in
            observation.withLock { observed in
                if method == "_harn/agentEvent" {
                    let event = HarnAgentEventParams(params)
                    let name = event?.kind.rawValue ?? "unrecognized"
                    let checkpoint = event?.metadata["checkpoint"]?["kind"]?.stringValue ?? "none"
                    observed.events["\(name):\(checkpoint)", default: 0] += 1
                }
                if method == "_harn/agentEvent",
                   let event = HarnAgentEventParams(params), event.kind == .typedCheckpoint,
                   event.metadata["checkpoint"]?["kind"]?.stringValue == "llm_call_start" {
                    let timestamp = ProcessInfo.processInfo.systemUptime
                    observed.firstModel = observed.firstModel ?? timestamp
                    observed.modelStarts.append(timestamp)
                }
                if let cache = params?["update"]?["_meta"]?["harn"]?["fields"]?["vm_baseline_cache"]?.stringValue {
                    observed.preparation = cache
                }
            }
            downstream?(method, params)
        }
        return observation
    }

    private func verifyRuntimeRequests(at requestLog: URL) throws -> [String: Int] {
        let records = try String(contentsOf: requestLog, encoding: .utf8).split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
        let methods = try records.map { try XCTUnwrap($0["method"] as? String) }
        XCTAssertEqual(methods.filter { $0 == "initialize" }.count, 2)
        XCTAssertEqual(methods.filter { $0 == "_harn/providerCatalog" }.count, 2)
        // A steer is a `session/prompt` delivery, not a turn of its own.
        let steers = methods.indices.filter { methods[$0] == "session/prompt" && records[$0]["delivery"] is String }
        XCTAssertEqual(steers.map { records[$0]["delivery"] as? String }, ["steer"])
        let prompts = methods.indices.filter { methods[$0] == "session/prompt" && records[$0]["delivery"] as? String == nil }
        XCTAssertEqual(prompts.count, 3)
        guard prompts.count == 3 else { throw CocoaError(.fileReadCorruptFile) }
        let processIDs = try prompts.map { try XCTUnwrap(records[$0]["processId"] as? Int) }
        XCTAssertEqual(processIDs[0], processIDs[1])
        XCTAssertNotEqual(processIDs[1], processIDs[2])
        let secondTurn = methods[(prompts[0] + 1)..<prompts[1]]
        let census = [
            "totalInitialize": methods.filter { $0 == "initialize" }.count,
            "totalProviderCatalog": methods.filter { $0 == "_harn/providerCatalog" }.count,
            "totalPrompts": prompts.count,
            "secondTurnInitialize": secondTurn.filter { $0 == "initialize" }.count,
            "secondTurnProviderCatalog": secondTurn.filter { $0 == "_harn/providerCatalog" }.count
        ]
        return census
    }

    @MainActor
    func testBundledRuntimeDeliversFreshHostCallbacksBeforeAndAfterStop() async throws {
        let launcher = try requireIDELauncher()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("warm-native-host-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pipeline = try XCTUnwrap(HarnVMBridge.resolvePipeline(
            named: "infra/first-run-probe", projectRoot: root.path, workspaceTrust: .trusted
        ))
        let runtime = HarnWorkspaceRuntime()
        defer { runtime.retire() }
        let config = HarnVMConfig(timeoutSeconds: 60, extraEnvironment: ["HARN_ACP_VERBOSE": "1"])
        let calls = MutexBox(initialState: [String]())
        let preparation = MutexBox(initialState: [String: String]())
        var firstTurn: HarnAgentTurn?
        var lastTurn: HarnAgentTurn?
        var sessionIDs = Set<String>()

        for label in ["first", "stopped", "second", "crashed", "recovered"] {
            let lease = try await runtime.acquire(
                launcher: launcher, config: config, pipelinePath: pipeline,
                projectRoot: root.path, mode: nil
            )
            defer { runtime.release(lease) }
            lastTurn = lease.turn
            if let firstTurn {
                XCTAssertEqual(lease.turn === firstTurn, label != "recovered",
                               "only a crashed process should be replaced")
            }
            firstTurn = firstTurn ?? lease.turn
            let callbacks = HostCallbackRegistry()
            callbacks.register("host.runtime.set_result") { args in
                XCTAssertEqual(args["text"]?.stringValue, "session-new-ok")
                calls.withLock { $0.append(label) }
                if label == "stopped" { lease.turn.cancel() }
                if label == "crashed" { _ = await lease.turn.bridge.waitForExit(timeout: 0) }
                return .bool(true)
            }
            let context = AgentContext(projectRoot: root.path, task: label)
            context.hostCallbacks = callbacks
            let delegate = MinimalAgentDelegate()
            let host = HarnHostServer(
                context: context, environment: MinimalAgentEnvironment(projectRoot: root.path),
                delegate: delegate,
                pipelineBridge: HarnPipelineBridge(
                    agentDelegate: delegate, startTime: Date(), workspaceAnchorProjectRoot: root.path
                )
            )
            host.attach(to: lease.turn.bridge)
            let hostNotification = lease.turn.bridge.onNotification
            lease.turn.bridge.onNotification = { method, params in
                if let cache = params?["update"]?["_meta"]?["harn"]?["fields"]?["vm_baseline_cache"]?.stringValue {
                    preparation.withLock { $0[label] = cache }
                }
                hostNotification?(method, params)
            }
            let receipt: HarnAgentTurn.Receipt
            do {
                receipt = try await lease.turn.run(.init(
                    pipelinePath: pipeline, task: label, projectRoot: root.path
                ))
            } catch {
                guard label == "crashed" else { throw error }
                XCTAssertFalse(lease.turn.bridge.isReusable)
                continue
            }
            XCTAssertNotEqual(label, "crashed", "a killed runtime must not report successful completion")
            XCTAssertEqual(receipt.promptStopReason, label == "stopped" ? "cancelled" : "end_turn")
            if label == "stopped" { XCTAssertEqual(receipt.terminal?.kind, .userCancelled) }
            XCTAssertTrue(lease.turn.bridge.isReusable)
            sessionIDs.insert(try XCTUnwrap(lease.turn.bridge.sessionId))
            withExtendedLifetime(host) {}
        }

        XCTAssertEqual(calls.withLock { $0 }, ["first", "stopped", "second", "crashed", "recovered"],
                       "Stop must fire in a reached host call and the following turn must reach its own host")
        XCTAssertEqual(preparation.withLock { $0 }, [
            "first": "miss", "stopped": "hit", "second": "hit", "crashed": "hit", "recovered": "miss"
        ],
                       "warm preparation must survive a cooperatively cancelled prompt")
        XCTAssertEqual(sessionIDs.count, 4, "fresh sessions must isolate turn authority")
        runtime.retire()
        if let lastTurn { _ = await lastTurn.bridge.waitForExit(timeout: 5) }
    }

    private func requireIDELauncher() throws -> HarnRuntimeLauncher {
        let launcher = HarnVMBridge.findRuntimeLauncher(config: HarnVMConfig())
        _ = try SubprocessIntegrationTestSupport.requireResolved(launcher?.binaryPath, named: "IDE runtime")
        return try XCTUnwrap(launcher)
    }
}

private struct ModelStartObservation {
    var sent: TimeInterval?
    var acquired: TimeInterval?
    var dispatched: TimeInterval?
    var firstModel: TimeInterval?
    var modelStarts: [TimeInterval] = []
    var preparation: String?
    var events: [String: Int] = [:]

    /// Send to runtime ready, ready to prompt dispatch, dispatch to first model call.
    var phases: [String: TimeInterval] {
        guard let sent, let acquired, let dispatched, let firstModel else { return [:] }
        return ["acquire": acquired - sent, "toDispatch": dispatched - acquired, "toModel": firstModel - dispatched]
    }
}

private final class WarmRuntimeAcceptanceDelegate: AgentDelegate {
    let delivered = MutexBox(initialState: [String]())
    let deliveredAt = MutexBox(initialState: Optional<TimeInterval>.none)
    let toolErrors = MutexBox(initialState: [String]())

    func agentDidFinishToolCall(id: String, name: String, result: String, isError: Bool, nodeId: UUID) {
        if isError { toolErrors.withLock { $0.append("\(name): \(result)") } }
    }

    func agentDidDeliverInjectedUserMessage(messageId: String, content: String?) {
        delivered.withLock { $0.append(messageId) }
        deliveredAt.withLock { $0 = ProcessInfo.processInfo.systemUptime }
    }
}
