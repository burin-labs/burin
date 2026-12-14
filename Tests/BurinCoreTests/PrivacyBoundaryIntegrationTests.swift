import AcceptanceSupport
import XCTest
@testable import BurinCore

final class PrivacyBoundaryIntegrationTests: XCTestCase {
    private enum ProbeOutcome { case allowed, localOnlyRefusal, malformedRefusal }

    private struct Probe {
        let profile: PrivacyProfile?
        let provider: String
        let outcome: ProbeOutcome
    }

    private func writeProviderProbe(provider: String, to pipeline: URL) throws {
        try #"""
        fn main(harness: Harness) {
          let result = harness.llm.call("privacy transport probe", nil, {
            provider: "\#(provider)", model: "llama-3.3-70b-versatile", max_tokens: 16, retries: 0, stream: false,
          })
          assert(result.text == "privacy transport fired", "MODEL_RESPONSE_MISSING")
          harness.stdio.println("MODEL_TRANSPORT_FIRED")
        }
        """#.write(to: pipeline, atomically: true, encoding: .utf8)
    }

    private func writeConsent(_ probe: Probe, to config: URL) throws {
        if probe.outcome == .malformedRefusal {
            try Data(#"{"privacy":{"inferenceReach":"secret-canary","allowTrainingDiscounts":false}}"#.utf8).write(to: config)
        } else if let profile = probe.profile {
            try JSONEncoder().encode(["privacy": profile]).write(to: config)
        } else {
            try Data(#"{"unrelated":true}"#.utf8).write(to: config)
        }
    }

    override func setUpWithError() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
    }

    func testNativeBridgeRefusesHostedInferenceBeforeProviderTransport() async throws {
        let binary = try SubprocessIntegrationTestSupport.requireHarnBinary()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("burin-model-privacy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let receipt = directory.appendingPathComponent("requests.json")
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/privacy-model-server.py")
        server.arguments = ["python3", fixture.path, receipt.path, String(ProcessInfo.processInfo.processIdentifier)]
        let serverOutput = Pipe()
        server.standardOutput = serverOutput
        try server.run()
        defer {
            server.terminate()
            server.waitUntilExit()
        }
        var endpointData = Data()
        while let byte = try serverOutput.fileHandleForReading.read(upToCount: 1), !byte.isEmpty {
            if byte == Data([10]) { break }
            endpointData.append(byte)
        }
        let endpoint = try XCTUnwrap(String(data: endpointData, encoding: .utf8))
        XCTAssertTrue(endpoint.hasPrefix("http://127.0.0.1:"), "the provider listener must bind before prompting")
        let providers = directory.appendingPathComponent("providers.toml")
        try "[providers.groq]\nbase_url = \"\(endpoint)/v1\"\nauth_style = \"none\"\n[providers.local]\nbase_url = \"\(endpoint)\"\nauth_style = \"none\"\n"
            .write(to: providers, atomically: true, encoding: .utf8)
        let pipeline = directory.appendingPathComponent("model.harn")
        let config = directory.appendingPathComponent("config.json")
        let wide = PrivacyProfile(inferenceReach: .anyHosted, allowTrainingDiscounts: true)
        let discountsWithoutHostedConsent = PrivacyProfile(inferenceReach: .localOnly, allowTrainingDiscounts: true)
        // The explicit hosted positive makes the same request counter nonempty
        // before the missing-consent and local-only negatives measure zero.
        let cases: [Probe] = [
            .init(profile: wide, provider: "groq", outcome: .allowed),
            .init(profile: nil, provider: "groq", outcome: .localOnlyRefusal),
            .init(profile: PrivacyProfile(inferenceReach: .localOnly), provider: "groq", outcome: .localOnlyRefusal),
            .init(profile: discountsWithoutHostedConsent, provider: "groq", outcome: .localOnlyRefusal),
            .init(profile: nil, provider: "local", outcome: .allowed),
            .init(profile: nil, provider: "groq", outcome: .malformedRefusal)
        ]
        for probe in cases {
            try writeProviderProbe(provider: probe.provider, to: pipeline)
            try writeConsent(probe, to: config)
            let before = try JSONDecoder().decode([String].self, from: Data(contentsOf: receipt)).count
            let bridge = HarnAgentTurn(binaryPath: binary, config: HarnVMConfig(
                timeoutSeconds: 20,
                extraEnvironment: ["HARN_HOST_PROVIDERS_CONFIG": providers.path,
                                   "GROQ_BASE_URL": endpoint + "/v1", "GROQ_API_KEY": "synthetic-privacy-probe",
                                   "LOCAL_LLM_BASE_URL": endpoint],
                sessionEnvironmentPolicy: .isolated, privacyProfilePath: config.path
            )).bridge
            let output = MutexBox(initialState: "")
            bridge.onNotification = { _, params in
                if let text = params?["update"]?["content"]?["text"]?.stringValue { output.withLock { $0 += text } }
            }
            var failure: Error?
            do {
                try await bridge.start(pipelinePath: pipeline.path, task: "privacy transport", projectRoot: directory.path)
            } catch { failure = error }
            bridge.cancel()
            _ = await bridge.waitForExit(timeout: 5)
            let paths = try JSONDecoder().decode([String].self, from: Data(contentsOf: receipt))
            if probe.outcome == .allowed {
                XCTAssertNil(failure, "\(probe.provider): \(String(describing: probe.profile))")
                XCTAssertEqual(Array(paths.dropFirst(before)), ["/v1/chat/completions"])
                XCTAssertTrue(output.withLock { $0 }.contains("MODEL_TRANSPORT_FIRED"))
            } else {
                XCTAssertNotNil(failure, "the actual model call must be refused")
                if probe.outcome == .malformedRefusal {
                    XCTAssertTrue(failure is PrivacyProfileError)
                    XCTAssertFalse(String(describing: failure).contains("secret-canary"))
                } else {
                    XCTAssertTrue(String(describing: failure).contains("inference_boundary.local_only"), "\(String(describing: failure))")
                }
                XCTAssertEqual(paths.count, before, "a forbidden model must not reach provider transport")
                XCTAssertFalse(output.withLock { $0 }.contains("MODEL_TRANSPORT_FIRED"))
            }
        }
    }

    func testForkedRunReloadsTheTighterSavedCeiling() async throws {
        try await assertForkReloadsTheTighterSavedCeiling(selectAcknowledgedSource: false)
    }

    func testForkAfterAcknowledgedSourceReloadsTheTighterSavedCeiling() async throws {
        try await assertForkReloadsTheTighterSavedCeiling(selectAcknowledgedSource: true)
    }

    func testForkBeforeAcknowledgedSourceDiscardsItAndReloadsTheTighterSavedCeiling() async throws {
        try await assertForkReloadsTheTighterSavedCeiling(selectAcknowledgedSource: true, beforeSource: true)
    }

    private func assertForkReloadsTheTighterSavedCeiling(selectAcknowledgedSource: Bool, beforeSource: Bool = false) async throws {
        let binary = try SubprocessIntegrationTestSupport.requireHarnBinary()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("burin-fork-privacy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let workspaceRoot = HarnCanonicalSessionStore(projectRoot: directory).projectRoot
        let pipeline = directory.appendingPathComponent("fork.harn")
        let config = directory.appendingPathComponent("config.json")
        let rootLiteral = try SubprocessIntegrationTestSupport.harnStringLiteral(workspaceRoot.path)
        try #"""
        import { agent_session_init, agent_session_flush } from "std/agent/state"
        fn main(harness: Harness) {
          const session = agent_session_init(harness.agent, "fork privacy", nil, {root: \#(rootLiteral)})
          harness.stdio.println(harness.env.get("HARN_INFERENCE_BOUNDARY_JSON") ?? "MISSING")
          agent_session_flush(harness.agent, session.session_id)
        }
        """#
            .write(to: pipeline, atomically: true, encoding: .utf8)
        let wide = PrivacyProfile(inferenceReach: .anyHosted, allowTrainingDiscounts: true)
        let tight = PrivacyProfile(inferenceReach: .localOnly)
        var sourceSession: String?
        var selectedSourceEvent: String?
        var selection = HarnSessionForkSelection.beginning
        for profile in [wide, tight] {
            try JSONEncoder().encode(["privacy": profile]).write(to: config)
            let turn = HarnAgentTurn(binaryPath: binary, config: HarnVMConfig(
                timeoutSeconds: 20, sessionEnvironmentPolicy: .isolated, privacyProfilePath: config.path
            ))
            let output = MutexBox(initialState: "")
            turn.bridge.onNotification = { _, params in
                if let text = params?["update"]?["content"]?["text"]?.stringValue { output.withLock { $0 += text } }
            }
            try await turn.bridge.start(
                pipelinePath: pipeline.path, task: "fork privacy", projectRoot: workspaceRoot.path,
                sessionStart: sourceSession.map { .fork(HarnSessionForkRequest(sourceSessionId: $0, selection: selection)) } ?? .new
            )
            let session = try XCTUnwrap(turn.bridge.sessionId)
            if selectAcknowledgedSource, sourceSession == nil {
                let acknowledged = try await turn.bridge.sendRequest(
                    method: HarnACPDispatchedMethod.harnSessionHistoryBoundaries.rawValue,
                    params: .object(["sessionId": .string(session)])
                )
                let history = try JSONDecoder().decode(
                    HarnCanonicalHistoryBoundaries.self, from: JSONEncoder().encode(acknowledged)
                )
                let position = try XCTUnwrap(history.positions.first, "the real runtime must acknowledge a source event")
                XCTAssertEqual(history.tip.sessionId, session)
                selectedSourceEvent = position.sourceEventId
                selection = beforeSource
                    ? .beforeSourceEvent(position.sourceEventId)
                    : .afterSourceEvent(position.sourceEventId)
            } else if let selectedSourceEvent {
                let acknowledged = try await turn.bridge.sendRequest(
                    method: HarnACPDispatchedMethod.harnSessionHistoryBoundaries.rawValue,
                    params: .object(["sessionId": .string(session)])
                )
                let history = try JSONDecoder().decode(
                    HarnCanonicalHistoryBoundaries.self, from: JSONEncoder().encode(acknowledged)
                )
                XCTAssertFalse(history.positions.isEmpty, "the continuation must reach canonical history")
                XCTAssertEqual(history.tip.sessionId, session)
                XCTAssertEqual(history.positions.contains { $0.sourceEventId == selectedSourceEvent }, !beforeSource)
            }
            turn.cancel()
            _ = await turn.bridge.waitForExit(timeout: 5)
            XCTAssertTrue(try HarnCanonicalSessionStore(projectRoot: workspaceRoot)
                .listSessions().contains { $0.id == session }, "the fixture must persist a real canonical session")
            if let sourceSession {
                XCTAssertNotEqual(session, sourceSession)
            }
            sourceSession = session
            XCTAssertTrue(output.withLock { $0 }.contains(profile.hostBoundaryJSON))
            if profile == tight { XCTAssertFalse(output.withLock { $0 }.contains(wide.hostBoundaryJSON)) }
        }
    }

    func testInheritedWhitespaceSourceRefusalNarrowsOnlyTheMeasuredGrant() async throws {
        let binary = try SubprocessIntegrationTestSupport.requireHarnBinary()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("burin-inherited-source-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pipeline = directory.appendingPathComponent("inherited.harn")
        try #"""
        fn main(harness: Harness) {
          assert(harness.env.get("BURIN_PRIVACY_SENTINEL") == "retained", "INHERITED_CONTROL_MISSING")
          assert(harness.env.get("HARN_INFERENCE_BOUNDARY_JSON") == "{\"reach\":\"local_only\",\"allow_training_discounts\":false}", "PRIVACY_FLOOR_MISSING")
          harness.stdio.println("INHERITED_TURN_FIRED")
        }
        """#.write(to: pipeline, atomically: true, encoding: .utf8)
        let source = "BURIN_WHITESPACE_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let bridge = HarnAgentTurn(binaryPath: binary, config: HarnVMConfig(
            timeoutSeconds: 20,
            extraEnvironment: [source + " ": "synthetic", "BURIN_PRIVACY_SENTINEL": "retained"],
            sessionEnvironmentPolicy: .inherited,
            privacyProfilePath: directory.appendingPathComponent("missing-config.json").path
        )).bridge
        let output = MutexBox(initialState: "")
        bridge.onNotification = { _, params in
            if let text = params?["update"]?["content"]?["text"]?.stringValue { output.withLock { $0 += text } }
        }
        try await bridge.start(pipelinePath: pipeline.path, task: "inherited source", projectRoot: directory.path)
        bridge.cancel()
        _ = await bridge.waitForExit(timeout: 5)
        XCTAssertTrue(bridge.unavailableInheritedEnvironmentNames.contains(source))
        XCTAssertTrue(output.withLock { $0 }.contains("INHERITED_TURN_FIRED"))
    }

    func testLauncherSecretIsRedactedFromChildOutputAndAnOrdinaryVariableIsNot() async throws {
        let binary = try SubprocessIntegrationTestSupport.requireHarnBinary()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("burin-launcher-secret-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pipeline = directory.appendingPathComponent("env.harn")
        try #"""
        import { command_run } from "std/command"
        fn main(harness: Harness) {
          const result = command_run(harness.tools, ["/usr/bin/env"], {timeout_ms: 30000})
          harness.stdio.println("ENV_FIRED " + to_string(result?.stdout ?? ""))
        }
        """#.write(to: pipeline, atomically: true, encoding: .utf8)
        let environment = [
            "PROBE_SERVICE_TOKEN": "launcher-secret-canary-value",
            "PROBE_ORDINARY_SETTING": "launcher-ordinary-value"
        ]
        let bridge = HarnAgentTurn(binaryPath: binary, config: HarnVMConfig(
            timeoutSeconds: 20,
            extraEnvironment: environment,
            sessionEnvironmentPolicy: .granting(environmentVariables: environment.keys),
            privacyProfilePath: directory.appendingPathComponent("missing-config.json").path
        )).bridge
        let output = MutexBox(initialState: "")
        bridge.onNotification = { _, params in
            if let text = params?["update"]?["content"]?["text"]?.stringValue { output.withLock { $0 += text } }
        }
        try await bridge.start(pipelinePath: pipeline.path, task: "launcher secret", projectRoot: directory.path)
        bridge.cancel()
        _ = await bridge.waitForExit(timeout: 5)
        let printed = output.withLock { $0 }
        XCTAssertTrue(printed.contains("ENV_FIRED"), printed)
        XCTAssertTrue(printed.contains("PROBE_ORDINARY_SETTING=launcher-ordinary-value"), printed)
        XCTAssertTrue(printed.contains("PROBE_SERVICE_TOKEN=[redacted]"), printed)
        XCTAssertFalse(printed.contains("launcher-secret-canary-value"), printed)
    }

    func testExplicitMissingGrantRefusesBeforePromptAndCannotBecomeOptional() async throws {
        let binary = try SubprocessIntegrationTestSupport.requireHarnBinary()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("burin-explicit-privacy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pipeline = directory.appendingPathComponent("explicit.harn")
        try "fn main(harness: Harness) { harness.stdio.println(\"PROMPT_MUST_NOT_FIRE\") }"
            .write(to: pipeline, atomically: true, encoding: .utf8)
        let missing = "BURIN_PRIVACY_MISSING_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let policy = HarnSessionEnvironmentPolicy(kind: .granted, grants: [
            .init(name: "required-explicit", sourceEnvironmentVariable: missing, exposedEnvironmentVariable: missing)
        ])
        let bridge = HarnAgentTurn(binaryPath: binary, config: HarnVMConfig(
            timeoutSeconds: 20, sessionEnvironmentPolicy: policy,
            privacyProfilePath: directory.appendingPathComponent("missing-config.json").path
        )).bridge
        let output = MutexBox(initialState: "")
        bridge.onNotification = { _, params in
            if let text = params?["update"]?["content"]?["text"]?.stringValue { output.withLock { $0 += text } }
        }
        do {
            try await bridge.start(pipelinePath: pipeline.path, task: "must refuse", projectRoot: directory.path)
            XCTFail("an explicit missing grant was treated as optional")
        } catch HarnVMError.rpcError(let code, _, let data) {
            XCTAssertEqual(code, -32602)
            XCTAssertEqual(data?["code"]?.stringValue, "environment_policy.source_variable_missing")
            XCTAssertEqual(data?["sourceVariable"]?.stringValue, missing)
        }
        bridge.cancel()
        _ = await bridge.waitForExit(timeout: 5)
        XCTAssertEqual(bridge.unavailableInheritedEnvironmentNames, [])
        XCTAssertFalse(output.withLock { $0 }.contains("PROMPT_MUST_NOT_FIRE"))
    }

    func testMachineCeilingIsInProcessAndPreservesEachPolicyChildContract() async throws {
        let binary = try SubprocessIntegrationTestSupport.requireHarnBinary()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("burin-privacy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pipeline = directory.appendingPathComponent("privacy.harn")
        let config = directory.appendingPathComponent("config.json")
        try Data(#"{"privacy":{"inferenceReach":"localOnly","allowTrainingDiscounts":false}}"#.utf8).write(to: config)
        try #"""
        fn main(harness: Harness) {
          harness.stdio.println("runtime-boundary=${harness.env.get("HARN_INFERENCE_BOUNDARY_JSON") ?? "MISSING"}")
          let child = harness.tools.run_command({argv: ["sh", "-c", "if [ -n \"$HARN_INFERENCE_BOUNDARY_JSON\" ]; then echo boundary=LEAKED; else echo boundary=WITHHELD; fi; if [ -n \"$BURIN_PRIVACY_SENTINEL\" ]; then echo sentinel=RETAINED; else echo sentinel=WITHHELD; fi"], cwd: "."})
          harness.stdio.println("child-exit=${child.exit_code}")
          harness.stdio.println(child.stdout)
        }
        """#.write(to: pipeline, atomically: true, encoding: .utf8)
        let environment = [
            "BURIN_PRIVACY_SENTINEL": "unrelated-inherited-control",
            PrivacyProfile.hostBoundaryEnvironmentKey: PrivacyProfile(inferenceReach: .anyHosted, allowTrainingDiscounts: true).hostBoundaryJSON
        ]
        let policies: [HarnSessionEnvironmentPolicy] = [.inherited, .isolated, .granting(environmentVariables: environment.keys)]
        for policy in policies {
            let bridge = HarnAgentTurn(binaryPath: binary, config: HarnVMConfig(
                timeoutSeconds: 20, extraEnvironment: environment,
                sessionEnvironmentPolicy: policy, privacyProfilePath: config.path
            )).bridge
            let delegate = MinimalAgentDelegate()
            let context = AgentContext(projectRoot: directory.path, task: "privacy authority")
            context.hostCallbacks = HostCallbackRegistry()
            let hostServer = HarnHostServer(
                context: context,
                environment: MinimalAgentEnvironment(projectRoot: directory.path),
                delegate: delegate,
                pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
            )
            hostServer.attach(to: bridge)
            let downstreamNotificationHandler = bridge.onNotification
            let output = MutexBox(initialState: "")
            bridge.onNotification = { method, params in
                if method == "session/update", let text = params?["update"]?["content"]?["text"]?.stringValue {
                    output.withLock { $0 += text }
                }
                downstreamNotificationHandler?(method, params)
            }
            do {
                try await bridge.start(pipelinePath: pipeline.path, task: "privacy authority", projectRoot: directory.path)
            } catch {
                bridge.cancel()
                _ = await bridge.waitForExit(timeout: 5)
                throw error
            }
            bridge.cancel()
            _ = await bridge.waitForExit(timeout: 5)
            let text = output.withLock { $0 }
            XCTAssertTrue(text.contains("runtime-boundary=\(PrivacyProfile(inferenceReach: .localOnly).hostBoundaryJSON)"), "\(policy.kind): \(text)")
            XCTAssertTrue(text.contains("child-exit=0"), "the real child must fire: \(text)")
            XCTAssertTrue(text.contains("boundary=WITHHELD"), text)
            XCTAssertFalse(text.contains("boundary=LEAKED"), text)
            XCTAssertTrue(text.contains(policy.kind == .isolated ? "sentinel=WITHHELD" : "sentinel=RETAINED"), text)
        }
    }
}
