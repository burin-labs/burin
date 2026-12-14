import XCTest

@testable import BurinCore

/// Every route into the pipeline must tell the agent which connectors it has.
///
/// A connected service could be installed, credentialed and healthy and still
/// never reach the macOS IDE's agent, because the IDE registers its own
/// `host.runtime.pipeline_input` callback and that callback carried no
/// `connected_services` key — so `assistant-workspace.harn` resolved the
/// admitted list to `[]` and admitted no connector tools, with nothing on
/// screen to say a connector existed (bc#6294).
///
/// The key is now filled in by the one host handler every Swift route passes
/// through, so these exercise that handler rather than any single host's
/// payload builder.
final class RuntimePipelineInputConnectedServicesTests: XCTestCase {
    override func setUp() {
        super.setUp()
        ConnectedServiceAdmission.forgetCachedRegistryRead()
    }

    override func tearDown() {
        ConnectedServiceAdmission.forgetCachedRegistryRead()
        super.tearDown()
    }

    private func makeProjectRoot() -> String {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-connected-services-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root.path
    }

    private func deliveredPipelineInput(
        projectRoot: String,
        callbacks: HostCallbackRegistry?,
        harnBinaryPath: String? = nil,
        task: String = "connector task",
        config: AgentPipelineConfig? = nil
    ) async throws -> ACPValue {
        let context = AgentContext(projectRoot: projectRoot, task: task)
        context.hostCallbacks = callbacks ?? HostCallbackRegistry()
        context.config = config ?? AgentPipelineConfig(
            selectedModelId: "ollama-gemma4",
            selectedProvider: "ollama",
            maxDurationSeconds: 120,
            enableReflection: false,
            planOnly: false,
            harnBinaryPath: harnBinaryPath
        )
        let environment = MinimalAgentEnvironment(projectRoot: projectRoot)
        let delegate = MinimalAgentDelegate()
        let server = HarnHostServer(
            context: context,
            environment: environment,
            delegate: delegate,
            pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        )
        XCTAssertNil(server.latestPipelineInputKeys, "constructing callbacks is not a session input observation")
        let delivered = try await server.handleHostInvoke(
            capability: "runtime",
            op: "pipeline_input",
            params: .object([:])
        )
        XCTAssertEqual(server.latestPipelineInputKeys, delivered.objectValue?.keys.sorted())
        XCTAssertTrue(server.latestPipelineInputKeys?.contains("connected_services") == true)
        return delivered
    }

    private func agentPipelineRunnerCallbacks(projectRoot: String) -> HostCallbackRegistry {
        let environment = MockAgentEnvironment(projectRoot: projectRoot)
        environment.agentMode = .agent
        let runner = AgentPipelineRunner(
            config: AgentPipelineConfig(
                selectedModelId: "ollama-gemma4",
                selectedProvider: "ollama",
                maxDurationSeconds: 120,
                enableReflection: false,
                planOnly: false
            ),
            environment: environment,
            delegate: MockAgentDelegate()
        )
        return runner.makeBaseHostCallbacks(task: "connector task", environment: environment)
    }

    /// A host that registers a callback used to short-circuit the default that
    /// emitted the key, which is exactly how the IDE went blind.
    func testAHostWithItsOwnPayloadStillDeliversConnectedServices() async throws {
        let projectRoot = makeProjectRoot()
        let callbacks = HostCallbackRegistry()
        callbacks.register("host.runtime.pipeline_input") { _ in
            .dict(["task": .string("connector task")])
        }

        let delivered = try await deliveredPipelineInput(projectRoot: projectRoot, callbacks: callbacks)

        XCTAssertNotNil(
            delivered.objectValue?["connected_services"]?.objectValue?["enabled"]?.arrayValue,
            "a registered pipeline_input callback must not leave the agent without connected_services"
        )
        XCTAssertEqual(delivered.objectValue?["task"]?.stringValue, "connector task")
    }

    /// The headless/CLI Swift host's real registrations, not a stand-in.
    func testAgentPipelineRunnerCallbacksDeliverConnectedServices() async throws {
        let projectRoot = makeProjectRoot()
        let delivered = try await deliveredPipelineInput(
            projectRoot: projectRoot,
            callbacks: agentPipelineRunnerCallbacks(projectRoot: projectRoot)
        )

        XCTAssertNotNil(
            delivered.objectValue?["connected_services"]?.objectValue?["enabled"]?.arrayValue,
            "AgentPipelineRunner's registered callback must not leave the agent without connected_services"
        )
    }

    func testTheDefaultPayloadDeliversConnectedServices() async throws {
        let delivered = try await deliveredPipelineInput(
            projectRoot: makeProjectRoot(),
            callbacks: nil
        )

        XCTAssertNotNil(
            delivered.objectValue?["connected_services"]?.objectValue?["enabled"]?.arrayValue,
            "the default pipeline input must carry connected_services"
        )
    }

    /// Direct Harn debug launches receive the same required selected mode as
    /// the product's runtime callback, so the default payload must carry it.
    ///
    func testTheDefaultPayloadDeliversSelectedMode() async throws {
        let delivered = try await deliveredPipelineInput(
            projectRoot: makeProjectRoot(),
            callbacks: nil
        )

        XCTAssertEqual(
            delivered.objectValue?["selected_mode"]?.stringValue,
            AgentMode.agent.rawValue.lowercased(),
            "the default pipeline input must carry the environment's agent mode"
        )
    }

    func testTheDefaultPayloadUsesSharedTaskAndStateRoot() async throws {
        for task in [" \n connector task \t", " \n\t"] {
            let delivered = try await deliveredPipelineInput(
                projectRoot: makeProjectRoot(), callbacks: nil, task: task
            )
            XCTAssertEqual(delivered.objectValue?["user_state_root"]?.stringValue,
                           BurinPlatformPaths.userStateDirectory)
            let trimmed = task.trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertEqual(delivered.objectValue?["task"]?.stringValue, trimmed.isEmpty ? nil : trimmed)
        }
    }

    func testTheDefaultPayloadPreservesFallbackOverlays() async throws {
        let projectRoot = makeProjectRoot()
        let config = AgentPipelineConfig(
            selectedModelId: "ollama-gemma4", selectedProvider: "ollama",
            executorModelId: "executor-fixture", executorProvider: "executor-provider",
            smartModelId: "smart-fixture", smartProvider: "smart-provider",
            maxDurationSeconds: 123, enableReflection: true, planOnly: true,
            verifyCommand: "fixture-verify", contextWindow: 456
        )
        let delivered = try await deliveredPipelineInput(
            projectRoot: projectRoot, callbacks: nil, config: config
        )
        let payload = try XCTUnwrap(delivered.objectValue)
        for (key, expected) in [
            "selected_model": "ollama-gemma4", "selected_provider": "ollama",
            "selected_reasoning_policy": "auto", "executor_model": "executor-fixture",
            "executor_provider": "executor-provider", "smart_model": "smart-fixture",
            "smart_provider": "smart-provider", "smart_reasoning_policy": "auto",
            "verify_command": "fixture-verify"
        ] {
            XCTAssertEqual(payload[key]?.stringValue, expected, key)
        }
        XCTAssertEqual(payload["timeout_seconds"]?.doubleValue, 123)
        XCTAssertEqual(payload["enable_reflection"]?.boolValue, true)
        XCTAssertEqual(payload["plan_only"]?.boolValue, true)
        XCTAssertEqual(payload["selected_model_context_window"]?.intValue, 456)
        XCTAssertEqual(payload["execution"]?.objectValue?["cwd"]?.stringValue, projectRoot)
        XCTAssertNotNil(payload["external_actions"]?.objectValue?["approval_mode"]?.stringValue)
        for (key, expected) in AgentSettings.load().pipelineInputFields {
            XCTAssertEqual(payload[key]?.boolValue, expected, key)
        }
    }

    /// The stronger form of the assertion above, and the reason the carve-out
    /// below could be deleted: hold the default payload to the same contract
    /// every other route is held to. A key-by-key assertion can drift from the
    /// schema; this cannot.
    func testTheDefaultPayloadMatchesTheContract() async throws {
        let delivered = try await deliveredPipelineInput(
            projectRoot: makeProjectRoot(),
            callbacks: nil
        )

        try SchemaContractAssertions.assertEncodableValue(
            delivered,
            matchesSchemaNamed: "llm_pipeline_input"
        )
    }

    /// The seam defaults the key; it does not overrule a host that resolved
    /// admission for its own session.
    func testAHostThatResolvedAdmissionItselfKeepsItsAnswer() async throws {
        let callbacks = HostCallbackRegistry()
        callbacks.register("host.runtime.pipeline_input") { _ in
            .dict(["connected_services": .dict(["enabled": .list([.string("duffel")])])])
        }

        let delivered = try await deliveredPipelineInput(
            projectRoot: makeProjectRoot(),
            callbacks: callbacks
        )

        XCTAssertEqual(
            delivered.objectValue?["connected_services"]?.objectValue?["enabled"]?.arrayValue?
                .compactMap { $0.stringValue },
            ["duffel"]
        )
    }

    /// What crosses the seam on the product route is what the contract
    /// describes — including the key the seam itself fills in, which is why
    /// this validates the delivered payload rather than the host's own.
    ///
    /// The default payload is now held to the same contract by
    /// `testTheDefaultPayloadMatchesTheContract` above; the carve-out that used
    /// to sit here was for the missing `selected_mode` closed in bc#6305.
    func testDeliveredPipelineInputMatchesTheContract() async throws {
        let projectRoot = makeProjectRoot()
        let delivered = try await deliveredPipelineInput(
            projectRoot: projectRoot,
            callbacks: agentPipelineRunnerCallbacks(projectRoot: projectRoot)
        )

        try SchemaContractAssertions.assertEncodableValue(
            delivered,
            matchesSchemaNamed: "llm_pipeline_input"
        )
    }

    #if os(macOS) || os(Linux)
    /// A `harn` stand-in reporting one usable connector and one that is
    /// installed but uncredentialed.
    private func projectRootWithFakeHarn() throws -> (root: String, harn: String) {
        let root = makeProjectRoot()
        // A project manifest keeps the connector package boundary on this
        // directory instead of staging Burin's bundled projection.
        try Data("[package]\nname = \"fixture\"\n".utf8)
            .write(to: URL(fileURLWithPath: root).appendingPathComponent("harn.toml"))

        let report = """
        {"schemaVersion":1,"ok":true,"data":{"schema_version":1,"connectors":[\
        {"id":"duffel","installed":true,"usable":true,"status":"healthy",\
        "reason":"connector is installed and credentials are present"},\
        {"id":"google_workspace","installed":true,"usable":false,"status":"missing_auth",\
        "reason":"private diagnostic","missing_secrets":["google/access-token"],\
        "service":{"name":"Google Workspace","description":"Calendar and mail."},\
        "recovery":{"missing_auth":"Finish Google Workspace setup."}}]}}
        """
        let harn = URL(fileURLWithPath: root).appendingPathComponent("fake-harn.sh")
        try Data("#!/bin/sh\nprintf '%s\\n' '\(report)'\n".utf8).write(to: harn)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: harn.path)
        return (root, harn.path)
    }

    /// bc#6294's falsifier, run forward: a connector Harn reports usable
    /// reaches the pipeline named in `connected_services.enabled`, through a
    /// host that emits its own payload and no connector key of its own — the
    /// shape both IDE routes have. Nothing is stubbed between the report and
    /// the payload: the real subprocess runs, the real envelope decodes, and
    /// the real seam assembles what the Harn VM receives.
    func testAUsableConnectorReachesThePipelineThroughTheHostSeam() async throws {
        let fixture = try projectRootWithFakeHarn()
        let callbacks = HostCallbackRegistry()
        callbacks.register("host.runtime.pipeline_input") { _ in
            .dict(["task": .string("connector task")])
        }

        let delivered = try await deliveredPipelineInput(
            projectRoot: fixture.root,
            callbacks: callbacks,
            harnBinaryPath: fixture.harn
        )

        XCTAssertEqual(
            delivered.objectValue?["connected_services"]?.objectValue?["enabled"]?.arrayValue?
                .compactMap { $0.stringValue },
            ["duffel"],
            "a usable connector must reach the agent, and an uncredentialed one must not"
        )
        let unavailable = try XCTUnwrap(
            delivered.objectValue?["connected_services"]?.objectValue?["unavailable"]?.arrayValue
        )
        XCTAssertEqual(unavailable.count, 1)
        XCTAssertEqual(unavailable[0].objectValue?["id"]?.stringValue, "google_workspace")
        XCTAssertEqual(unavailable[0].objectValue?["name"]?.stringValue, "Google Workspace")
        XCTAssertEqual(unavailable[0].objectValue?["status"]?.stringValue, "missing_auth")
        XCTAssertEqual(unavailable[0].objectValue?["recovery"]?.stringValue, "Finish Google Workspace setup.")
        let projected = String(describing: unavailable)
        XCTAssertFalse(projected.contains("google/access-token"))
        XCTAssertFalse(projected.contains("private diagnostic"))
    }

    /// The user's decline still outranks the registry, so the case above
    /// cannot be passing by admitting everything it is told about.
    func testADeclinedConnectorStaysOffTheAgentSurface() throws {
        let fixture = try projectRootWithFakeHarn()

        XCTAssertEqual(
            ConnectedServiceAdmission.resolve(
                projectRoot: fixture.root,
                settings: ConnectedServicesSettings(disabled: [.duffel]),
                vmConfig: HarnVMConfig(binaryPath: fixture.harn)
            ),
            []
        )
    }
    #endif
}
