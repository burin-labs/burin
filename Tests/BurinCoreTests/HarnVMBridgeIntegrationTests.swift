//
//  HarnVMBridgeIntegrationTests.swift
//  BurinCoreTests
//

import AcceptanceSupport
import XCTest
@testable import BurinCore

// MARK: - Integration (real harn binary)

final class HarnVMBridgeIntegrationTests: XCTestCase {
    // Spawns a live harn child over stdio; gated to the non-required
    // integration lane so an environmental subprocess crash can't SIGBUS the
    // whole required `swift test` run. See SubprocessIntegrationTestSupport.
    override func setUpWithError() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
    }

    override func tearDown() {
        ProviderRegistry.shared.resetToBundledCatalog()
        super.tearDown()
    }

    func testBundledHarnSupportsACPServeCommand() throws {
        let bin = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")

        let result = try runProcess(
            executableURL: URL(fileURLWithPath: bin),
            arguments: ["serve", "acp", "--help"],
            environment: [:]
        )

        XCTAssertEqual(result.exitCode, 0, result.combinedOutput)
        XCTAssertTrue(result.combinedOutput.contains("Usage: harn serve acp"))
        XCTAssertTrue(result.combinedOutput.contains("[FILE]"))
    }

    func testBundledHarnExecutionEvidenceRoundTripsThroughPublicRunView() throws {
        let bin = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")
        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("harn-evidence-view-\(UUID().uuidString)", isDirectory: true)
        let source = projectRoot.appendingPathComponent("main.harn")
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectRoot) }

        try """
        import { timed } from "std/timing"

        fn main(harness: Harness) {
          harness.obs.enable_tracing(true)
          const _ = timed(harness.clock, "burin.evidence.outer", {api_key: "must-not-project"}, { ->
            return timed(harness.clock, "burin.evidence.inner", {}, { -> return 42 })
          })
          harness.stdio.println("ok")
        }
        """.write(to: source, atomically: true, encoding: .utf8)

        let run = try TestProcessRunner.run(
            executableURL: URL(fileURLWithPath: bin),
            arguments: ["run", "--flight-recorder", source.lastPathComponent],
            currentDirectoryURL: projectRoot,
            environment: ProcessInfo.processInfo.environment
        )
        guard run.exitCode == 0 else {
            return XCTFail(run.combinedOutput)
        }

        let runRoot = projectRoot.appendingPathComponent(".harn-runs", isDirectory: true)
        let records = try FileManager.default.contentsOfDirectory(
            at: runRoot,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "json" && $0.lastPathComponent.hasPrefix("hxe-") }
        guard records.count == 1, let record = records.first else {
            return XCTFail("a canonical Harn execution must persist exactly one run record; found \(records.count)")
        }

        let view = try HarnRunSessionViewLoader(
            config: HarnVMConfig(binaryPath: bin, searchPATH: false)
        ).runView(path: record.path, projectRoot: projectRoot.path)

        XCTAssertEqual(view.schema, harnRunViewV1Schema)
        XCTAssertEqual(view.schemaVersion, 1)
        XCTAssertEqual(view.run.status, "completed")
        XCTAssertEqual(view.run.workflowId, "harn.execution")
        XCTAssertEqual(view.run.runId, view.evidence.executionId)
        XCTAssertTrue(view.run.runId.hasPrefix("hxe-"))
        let traceSpans = view.evidence.traceSpans
        let spanIDs = Set(traceSpans.map(\.spanId))
        XCTAssertGreaterThanOrEqual(traceSpans.count, 2)
        XCTAssertEqual(
            spanIDs.count,
            traceSpans.count,
            "the public projection must preserve one ordered row per Harn span"
        )
        let projectedSpans = traceSpans.filter { $0.name.hasPrefix("burin.evidence.") }
        XCTAssertEqual(
            projectedSpans.map(\.name),
            ["burin.evidence.inner", "burin.evidence.outer"],
            "Harn's completion order must survive the public projection"
        )
        XCTAssertEqual(
            try XCTUnwrap(projectedSpans.first).parentSpanId,
            try XCTUnwrap(projectedSpans.last).spanId,
            "the inner timing span must retain its outer parent"
        )
        XCTAssertEqual(
            try XCTUnwrap(projectedSpans.last).metadata["api_key"],
            .string("[redacted]"),
            "Burin must consume Harn's public redaction instead of raw span metadata"
        )
        XCTAssertTrue(view.evidence.gaps.isEmpty, "unexpected evidence gaps: \(view.evidence.gaps)")

        let recording = try XCTUnwrap(view.evidence.flightRecording)
        XCTAssertEqual(recording.executionId, view.run.runId)
        XCTAssertEqual(recording.valuePolicy, .omitted)
        XCTAssertGreaterThan(recording.retainedEvents, 0)
        XCTAssertEqual(recording.droppedEvents, 0)
        XCTAssertEqual(
            recording.path,
            ".harn-runs/flight-recordings/\(view.run.runId).json",
            "the local view must retain Harn's default relative artifact locator"
        )
    }

    func testNegotiatedWarningReachesNativeSession() async throws {
        let bin = try SubprocessIntegrationTestSupport.requireHarnBinary()
        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("harn-negotiated-warning-\(UUID().uuidString)", isDirectory: true)
        let pipeline = projectRoot.appendingPathComponent("warning.harn")
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectRoot) }
        try """
        pipeline default(harness: Harness, task: any) {
          harness.obs.log_warn("native-negotiation-canary")
        }
        """.write(to: pipeline, atomically: true, encoding: .utf8)

        let vm = makeHarnTestBridge(binaryPath: bin, config: HarnVMConfig(timeoutSeconds: 15))
        let warnings = MutexBox(initialState: [String]())
        vm.onNotification = { method, params in
            guard method == "session/update",
                  params?["update"]?["sessionUpdate"]?.stringValue == "log",
                  let message = params?["update"]?["_meta"]?["harn"]?["message"]?.stringValue else { return }
            warnings.withLock { $0.append(message) }
        }
        try await vm.start(pipelinePath: pipeline.path, task: "emit warning", projectRoot: projectRoot.path)
        vm.cancel()
        _ = await vm.waitForExit(timeout: 5)
        XCTAssertTrue(warnings.withLock { $0.contains("native-negotiation-canary") })
    }

    func testACPStructuredPromptContentReachesRealHarnPromptContent() async throws {
        let bin = try SubprocessIntegrationTestSupport.requireResolved(
            HarnVMBridge.findHarnBinary(config: HarnVMConfig()),
            named: "harn"
        )
        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("harn-prompt-content-\(UUID().uuidString)", isDirectory: true)
        let pipeline = projectRoot.appendingPathComponent("prompt-content.harn")
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectRoot) }

        try """
        pipeline default(harness: Harness, task: any) {
          harness.stdio.println("prompt_blocks=${len(prompt_content)}")
          harness.stdio.println("first_type=${prompt_content[0].type}")
          harness.stdio.println("image_base64=${prompt_content[0].base64}")
          harness.stdio.println("text=${prompt_content[1].text}")
        }
        """.write(to: pipeline, atomically: true, encoding: .utf8)

        let vm = makeHarnTestBridge(binaryPath: bin, config: HarnVMConfig(timeoutSeconds: 8))
        let env = MinimalAgentEnvironment(projectRoot: projectRoot.path)
        let delegate = CapturingVMDelegate()
        let context = AgentContext(
            projectRoot: projectRoot.path,
            task: "Describe this image",
            config: makePipelineConfig()
        )
        let pipelineBridge = HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        let hostServer = HarnHostServer(
            context: context,
            environment: env,
            delegate: delegate,
            pipelineBridge: pipelineBridge
        )
        hostServer.attach(to: vm)

        let downstreamNotificationHandler = vm.onNotification
        let visibleText = MutexBox(initialState: "")
        vm.onNotification = { method, params in
            if method == "session/update",
               let text = params?["update"]?["content"]?["text"]?.stringValue {
                visibleText.withLock { $0 += text }
            }
            downstreamNotificationHandler?(method, params)
        }

        try await vm.start(
            pipelinePath: pipeline.path,
            task: "Describe this image",
            projectRoot: projectRoot.path,
            promptContent: [
                .dict([
                    "type": .string("image"),
                    "media_type": .string("image/png"),
                    "base64": .string("aGVsbG8=")
                ]),
                .dict([
                    "type": .string("text"),
                    "text": .string("Describe this image")
                ])
            ]
        )
        vm.cancel()
        _ = await vm.waitForExit(timeout: 5)

        let capturedText = visibleText.withLock { $0 }
        XCTAssertTrue(capturedText.contains("prompt_blocks=2"), capturedText)
        XCTAssertTrue(capturedText.contains("first_type=image"), capturedText)
        XCTAssertTrue(capturedText.contains("image_base64=aGVsbG8="), capturedText)
        XCTAssertTrue(capturedText.contains("text=Describe this image"), capturedText)
    }

    func testACPGrantedEnvironmentAdmitsDeclaredValueAndClosesAmbientValue() async throws {
        let bin = try SubprocessIntegrationTestSupport.requireResolved(
            HarnVMBridge.findHarnBinary(config: HarnVMConfig()),
            named: "harn"
        )
        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("harn-granted-environment-\(UUID().uuidString)", isDirectory: true)
        let pipeline = projectRoot.appendingPathComponent("granted-environment.harn")
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectRoot) }

        try """
        pipeline default(harness: Harness, task: any) {
          harness.stdio.println("granted=${harness.env.get("BURIN_GRANTED_CANARY") ?? "missing"}")
          harness.stdio.println("ambient=${harness.env.get("BURIN_AMBIENT_CANARY") ?? "missing"}")
        }
        """.write(to: pipeline, atomically: true, encoding: .utf8)
        setenv("BURIN_AMBIENT_CANARY", "must-not-cross", 1)
        defer { unsetenv("BURIN_AMBIENT_CANARY") }

        let environment = ["BURIN_GRANTED_CANARY": "crossed-by-grant"]
        let vm = makeHarnTestBridge(
            binaryPath: bin,
            config: HarnVMConfig(
                timeoutSeconds: 8,
                extraEnvironment: environment,
                sessionEnvironmentPolicy: .granting(environmentVariables: environment.keys)
            )
        )
        let visibleText = MutexBox(initialState: "")
        vm.onNotification = { method, params in
            if method == "session/update",
               let text = params?["update"]?["content"]?["text"]?.stringValue {
                visibleText.withLock { $0 += text }
            }
        }

        try await vm.start(
            pipelinePath: pipeline.path,
            task: "exercise granted environment",
            projectRoot: projectRoot.path
        )
        vm.cancel()
        _ = await vm.waitForExit(timeout: 5)

        let capturedText = visibleText.withLock { $0 }
        XCTAssertTrue(capturedText.contains("granted=crossed-by-grant"), capturedText)
        XCTAssertTrue(capturedText.contains("ambient=missing"), capturedText)
        XCTAssertFalse(capturedText.contains("must-not-cross"), capturedText)
    }

    func testProviderCredentialBrokerFeedsDispatchWithoutExposingRawValueToACP() async throws {
        let bin = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")

        let envKey = "ANTHROPIC_API_KEY"
        let rawCredential = "broker-canary-\(UUID().uuidString)"
        let testNamespace = "burin.provider_auth.test.\(UUID().uuidString.lowercased())"
        let stagedCredentials = MutexBox(initialState: [String: String]())
        let broker = HarnProviderCredentialBroker(
            referenceNamespace: testNamespace,
            stageCredentials: { credentials in
                stagedCredentials.withLock { $0 = credentials }
                return .succeeded
            }
        )
        let reference = try XCTUnwrap(
            broker.references(for: [envKey: rawCredential])[envKey]
        )
        let account = String(reference.dropFirst(HarnProviderCredentialBroker.referencePrefix.count))
        XCTAssertEqual(stagedCredentials.withLock { $0[account] }, rawCredential)

        try assertAnthropicDispatchResolves(
            bin: bin,
            reference: reference,
            rawCredential: rawCredential,
            providerEnvironment: [
                "HARN_SECRET_PROVIDERS": "env",
                harnSecretEnvironmentKey(account): rawCredential
            ]
        )

        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("harn-provider-broker-\(UUID().uuidString)", isDirectory: true)
        let pipeline = projectRoot.appendingPathComponent("provider-broker.harn")
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectRoot) }
        try providerBrokerPipelineSource()
            .write(to: pipeline, atomically: true, encoding: .utf8)

        let environment = [envKey: reference]
        let secondRawCredential = "second-broker-canary-\(UUID().uuidString)"
        let backingRawCredential = "backing-broker-canary-\(UUID().uuidString)"
        setenv(envKey, rawCredential, 1)
        setenv("OPENAI_API_KEY", secondRawCredential, 1)
        setenv("HARN_SECRET_BURIN_PROVIDER_AUTH_OPENAI_API_KEY", backingRawCredential, 1)
        defer {
            unsetenv(envKey)
            unsetenv("OPENAI_API_KEY")
            unsetenv("HARN_SECRET_BURIN_PROVIDER_AUTH_OPENAI_API_KEY")
        }
        let vm = makeHarnTestBridge(
            binaryPath: bin,
            config: HarnVMConfig(
                timeoutSeconds: 8,
                extraEnvironment: environment,
                sessionEnvironmentPolicy: .granting(environmentVariables: environment.keys)
            )
        )
        let visibleText = MutexBox(initialState: "")
        vm.onNotification = { method, params in
            if method == "session/update",
               let text = params?["update"]?["content"]?["text"]?.stringValue {
                visibleText.withLock { $0 += text }
            }
        }

        try await vm.start(
            pipelinePath: pipeline.path,
            task: "exercise provider broker",
            projectRoot: projectRoot.path
        )
        vm.cancel()
        _ = await vm.waitForExit(timeout: 5)

        let capturedText = visibleText.withLock { $0 }
        XCTAssertTrue(capturedText.contains(reference))
        // The sentinel distinguishes a completed environment probe from an
        // empty child that failed before reading the credentials.
        let childBlocked = capturedText.contains("child_process=blocked")
        let childRanWithoutCredentials = capturedText.contains(
            "child_exit=0\nchild_credential=broker-child-probe-ran\n\nchild_stderr=\n"
        )
        XCTAssertTrue(childBlocked || childRanWithoutCredentials, capturedText)
        XCTAssertFalse(capturedText.contains(rawCredential))
        XCTAssertFalse(capturedText.contains(secondRawCredential))
        XCTAssertFalse(capturedText.contains(backingRawCredential))
    }

    func testLightweightPipelineRunnerSupportsGenericRuntimeInputAndResult() async throws {
        _ = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")

        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("harn-runner-\(UUID().uuidString)", isDirectory: true)
        let pipelineDirectory = projectRoot.appendingPathComponent(".burin/pipelines", isDirectory: true)
        let pipelineURL = pipelineDirectory.appendingPathComponent("echo-input.harn")

        try FileManager.default.createDirectory(at: pipelineDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectRoot) }
        try writeTrustedHostDispatchManifest(at: projectRoot)
        let bundledPipeline = try XCTUnwrap(
            HarnVMBridge.resolvePipeline(
                named: "infra/refresh-context",
                projectRoot: projectRoot.path,
                workspaceTrust: .trusted
            )
        )
        let runtimeModule = URL(fileURLWithPath: bundledPipeline)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("lib/host/runtime.harn")
        let runtimeModuleLiteral = try jsonStringLiteral(runtimeModule.path)

        let source = """
        import { host_pipeline_input, host_set_result } from \(runtimeModuleLiteral)

        pipeline echo_input(harness: Harness) {
          const ctx = host_pipeline_input(harness.env)
          host_set_result(harness, to_string(ctx?.message ?? "missing"))
        }
        """
        try source.write(to: pipelineURL, atomically: true, encoding: .utf8)

        let runner = LightweightPipelineRunner(projectRoot: projectRoot.path, workspaceTrust: .trusted)
        let result = try await runner.run(
            pipeline: "echo-input",
            input: .dict(["message": .string("hello from input")]),
            timeout: 10
        )

        XCTAssertEqual(result, "hello from input")
        let empty = try await runner.run(pipeline: "echo-input", input: .dict(["message": .string("")]), timeout: 10)
        XCTAssertEqual(empty, "", "an empty captured result is different from no callback")
    }

    func testRepositoryAndBudgetRefusedPathBlurbsReturnThroughTheIDEHost() async throws {
        _ = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")

        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("path-blurb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectRoot) }
        try "# Sample\n\nA small project for testing repository captions.\n"
            .write(to: projectRoot.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)

        let runner = LightweightPipelineRunner(
            projectRoot: projectRoot.path,
            extraEnvironment: ["HARN_SECRET_PROVIDERS": "env", "BURIN_SKIP_KEYCHAIN": "1"]
        )
        let result = try await runner.run(
            pipeline: "infra/path-blurbs",
            input: .dict(["paths": .list([
                .dict(["path": .string("README.md"), "kind": .string("file")])
            ])]),
            timeout: 20
        )

        XCTAssertNotNil(result, "the native host must capture the pipeline result")
        XCTAssertTrue(result?.contains("repository captions") == true, result ?? "no result")

        let budgetInput: HarnValue = .dict([
            "paths": .list([.dict(["path": .string("README.md"), "kind": .string("file")])]),
            "max_paths": .int(1),
            "repository_above": .bool(FileBlurbGenerationService.hasRepositoryAbove(projectRoot.path)),
            "settings": .dict([
                "enabled": .bool(true),
                "model": .string("auto"),
                "daily_spend_cap_usd": .float(0.25)
            ]),
            "budget_status": .string("unavailable")
        ])
        func checkRefusal(_ reason: String) async throws {
            let refused = try await runner.run(pipeline: "infra/model-path-blurbs", input: budgetInput)
            let data = try XCTUnwrap(refused?.data(using: .utf8), "the native host must capture the policy refusal")
            let report = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(report["reason"] as? String, reason)
            XCTAssertEqual(report["attempted"] as? Int, 0)
        }

        try await checkRefusal("off")
        let sandbox = BurinPlatformPaths.testProcessSandboxDirectory(
            temporaryDirectory: NSTemporaryDirectory(), processIdentifier: ProcessInfo.processInfo.processIdentifier
        )
        let trust = WorkspaceTrustStore.shared
        guard trust.path == (sandbox as NSString).appendingPathComponent("workspace-trust.json") else {
            return XCTFail("The test needs its own workspace trust store")
        }
        _ = try XCTUnwrap(trust.setTrustLevel(.trusted, forProjectRoot: projectRoot.path))
        defer { _ = trust.forget(projectRoot: projectRoot.path) }
        try await checkRefusal("usage_unavailable")
    }

    func testLightweightPipelineRunnerExecutesRefreshContextPipeline() async throws {
        _ = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")

        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("refresh-context-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectRoot) }

        let srcDir = projectRoot.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        let sourceFile = srcDir.appendingPathComponent("main.py")
        try "print('hi')\n".write(to: sourceFile, atomically: true, encoding: .utf8)

        let scannedResult = await scanTrusted(projectRoot.path)
        let scanResult = try XCTUnwrap(scannedResult)
        let runner = LightweightPipelineRunner(projectRoot: projectRoot.path, scanResult: scanResult)
        // This is a semantic subprocess integration, not a latency assertion.
        // Use the runner's operational backstop instead of making pass/fail
        // depend on a 20-second cold-runner race (observed 13.9s–23.8s in CI).
        let result = try await runner.run(
            pipeline: "infra/refresh-context",
            input: .dict([
                "changed_paths": .list([.string("src/main.py")]),
                "scan_mode": .string("incremental")
            ])
        )

        XCTAssertNotNil(result)
        XCTAssertTrue(result?.contains("queued_librarian=yes") == true)

        let store = try XCTUnwrap(DirectoryMetadataStore.load(from: projectRoot.path))
        let maintenance = store.resolve(directory: "").namespace(MetadataNamespace.maintenance)
        XCTAssertEqual(maintenance?["pendingSourceDirs"]?.stringList, ["src"])
        XCTAssertEqual(maintenance?["librarianQueued"]?.boolValue, true)
    }

    func testLightweightPipelineRunnerExecutesDeferredLibrarianPipelineWithoutLLMWhenMetadataIsReady() async throws {
        _ = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")

        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("librarian-refresh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectRoot) }

        let srcDir = projectRoot.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        let sourceFile = srcDir.appendingPathComponent("main.py")
        try """
        class ExperimentService:
            def create(self, name):
                return {"name": name}
        """.write(to: sourceFile, atomically: true, encoding: .utf8)

        let scannedResult = await scanTrusted(projectRoot.path)
        let scanResult = try XCTUnwrap(scannedResult)
        var store = DirectoryMetadataStore.build(from: scanResult, mergeInto: nil)
        var sourceMeta = store.entries["src"] ?? DirectoryMetadata()
        sourceMeta.setNamespace(MetadataNamespace.codebase, [
            "codePatterns": .list([.string("service objects")]),
            "fileCreationPattern": .string("copy src/main.py and rename the main type")
        ])
        store.entries["src"] = sourceMeta
        try store.save(to: projectRoot.path)

        let runner = LightweightPipelineRunner(projectRoot: projectRoot.path, scanResult: scanResult)
        // This path starts three real ACP subprocesses. Keep the opt-in lane
        // tolerant of loaded CI while the assertions below remain deterministic.
        let result = try await runner.run(
            pipeline: "infra/librarian-refresh",
            input: .dict([
                "changed_paths": .list([.string("src/main.py")]),
                "scan_mode": .string("deferred")
            ]),
            timeout: 90
        )

        XCTAssertNotNil(result)
        XCTAssertTrue(result?.contains("skills=") == true)

        let digestsDir = projectRoot.appendingPathComponent(".burin/context-digests", isDirectory: true)
        let templateManifest = projectRoot.appendingPathComponent(".burin/templates/manifest.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: digestsDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: templateManifest.path))

        let refreshed = try XCTUnwrap(DirectoryMetadataStore.load(from: projectRoot.path))
        let maintenance = refreshed.resolve(directory: "").namespace(MetadataNamespace.maintenance)
        XCTAssertEqual(maintenance?["librarianQueued"]?.boolValue, false)
        XCTAssertEqual(
            refreshed.enrichmentContractVersion,
            DirectoryMetadataStore.currentEnrichmentContractVersion
        )
        XCTAssertEqual(refreshed.effectiveReadyState(), "skilled")
    }

    func testBrokenPipelineCompileFailureSurfacesPromptErrorWithoutTimingOut() async throws {
        let bin = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")

        let projectRoot = try makeScratchProject(
            pipelineSource: "pipeline auto( {\n",
            seedReadyMetadata: false
        )
        defer { try? FileManager.default.removeItem(at: projectRoot) }

        // Startup includes process launch and the protocol handshake before compilation.
        let vm = makeHarnTestBridge(binaryPath: bin, config: HarnVMConfig())
        let dispatched = MutexBox(initialState: 0)
        do {
            try await vm.start(
                pipelinePath: projectRoot.appendingPathComponent(".burin/pipelines/auto.harn").path,
                task: "broken pipeline",
                projectRoot: projectRoot.path,
                onPromptDispatched: { dispatched.withLock { $0 += 1 } }
            )
            XCTFail("Expected prompt startup to fail for invalid pipeline syntax")
        } catch let error as HarnVMError {
            switch error {
            case .rpcError(let code, let message, _):
                XCTAssertEqual(code, -32000)
                XCTAssertTrue(message.contains("Compilation error"))
            default:
                XCTFail("Expected prompt RPC error, got \(error)")
            }
        }

        _ = await vm.waitForExit()

        XCTAssertEqual(dispatched.withLock { $0 }, 1)
        XCTAssertTrue(vm.stderrOutput.contains("Compilation error"))
        XCTAssertFalse(vm.stderrOutput.contains("timeout after"))
    }
}

extension HarnVMBridgeIntegrationTests {
    func testChildPipelineResultCallbackSettlesAsSuccessfulRun() async throws {
        _ = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("child-result-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let context = AgentContext(projectRoot: root.path, task: "child-result")
        context.directoryMetadata = DirectoryMetadataStore()
        let manager = MetadataManager(projectRoot: root.path)
        manager.metadataStore = context.directoryMetadata ?? DirectoryMetadataStore()
        context.metadataManager = manager
        let delegate = MinimalAgentDelegate()
        let server = HarnHostServer(
            context: context, environment: MinimalAgentEnvironment(projectRoot: root.path),
            delegate: delegate,
            pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date(), workspaceAnchorProjectRoot: root.path)
        )
        let result = await server.handleRunPipeline([.string("infra/refresh-context")])
        XCTAssertEqual(result, .bool(true), "the actual child result callback must return successful run_pipeline")
        let stored = try XCTUnwrap(DirectoryMetadataStore.load(from: root.path))
        XCTAssertNotNil(stored.entries["."]?.namespaces["maintenance"], "the child must execute its metadata write")
    }
}

func jsonStringLiteral(_ value: String) throws -> String {
    let data = try JSONSerialization.data(
        withJSONObject: value,
        options: [.fragmentsAllowed, .withoutEscapingSlashes]
    )
    guard let literal = String(data: data, encoding: .utf8) else {
        throw CocoaError(.fileWriteInapplicableStringEncoding)
    }
    return literal
}

private func assertAnthropicDispatchResolves(
    bin: String,
    reference: String,
    rawCredential: String,
    providerEnvironment: [String: String] = [:]
) throws {
    var environment = providerEnvironment
    environment["ANTHROPIC_API_KEY"] = reference
    let doctor = try runProcess(
        executableURL: URL(fileURLWithPath: bin),
        arguments: ["doctor", "--json"],
        environment: environment
    )
    // `doctor` exits non-zero when any unrelated health check is degraded.
    // This regression owns the provider-dispatch row, not aggregate machine health.
    XCTAssertFalse(doctor.stdout.isEmpty, doctor.combinedOutput)
    let doctorData = try XCTUnwrap(doctor.stdout.data(using: .utf8))
    let doctorJSON = try XCTUnwrap(
        JSONSerialization.jsonObject(with: doctorData) as? [String: Any]
    )
    let doctorPayload = try XCTUnwrap(doctorJSON["data"] as? [String: Any])
    let checks = try XCTUnwrap(doctorPayload["checks"] as? [[String: Any]])
    let providerCheck = try XCTUnwrap(checks.first { $0["id"] as? String == "creds:anthropic" })
    XCTAssertEqual(providerCheck["status"] as? String, "ok")
    XCTAssertFalse(doctor.combinedOutput.contains(rawCredential))
}

private func harnSecretEnvironmentKey(_ account: String) -> String {
    let normalized = account.uppercased().map { character in
        character.isASCII && (character.isLetter || character.isNumber)
            ? character
            : "_"
    }
    return "HARN_SECRET_\(String(normalized))"
}

private func providerBrokerPipelineSource() -> String {
    return """
    pipeline default(harness: Harness, task: any) {
      harness.stdio.println("credential=${harness.env.get(\"ANTHROPIC_API_KEY\") ?? \"missing\"}")
      const child = try {
        harness.process.run({
          program: "sh",
          args: [
            "-c",
            "command -v printenv >/dev/null || exit 79; printenv ANTHROPIC_API_KEY; printenv OPENAI_API_KEY; printenv HARN_SECRET_BURIN_PROVIDER_AUTH_OPENAI_API_KEY; printf 'broker-child-probe-ran\\\\n'",
          ],
        })
      }
      if is_ok(child) {
        const value = unwrap(child)
        harness.stdio.println("child_exit=${value.exit_code}")
        harness.stdio.println("child_credential=${value.stdout}")
        harness.stdio.println("child_stderr=${value.stderr}")
      } else {
        harness.stdio.println("child_process=blocked")
      }
    }
    """
}

func writeTrustedHostDispatchManifest(at projectRoot: URL) throws {
    try """
    [package]
    name = "burin-host-dispatch-integration-fixture"

    [check]
    trusted_host_dispatch = true
    """.write(
        to: projectRoot.appendingPathComponent("harn.toml"),
        atomically: true,
        encoding: .utf8
    )
}

private func scanTrusted(_ root: String) async -> ScanResult? {
    WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root)
    return await HarnHostlibScanner(projectRoot: root).scan()
}
