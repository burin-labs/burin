import AcceptanceSupport
import XCTest
@testable import BurinCore
import BurinHostCoreBindings

/// bc#8381: the IDE spawns a runtime and speaks ACP to it. Which runtime it
/// spawns decides whether the run reaches Burin's sandbox profile resolver at
/// all, so the argv is the load-bearing detail, not an implementation one.
final class HarnRuntimeLauncherTests: XCTestCase {
    @MainActor
    func testBareHarnAgentIsRefusedBeforeExecutableOrPromptDispatch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bare-agent-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = root.appendingPathComponent("runtime.py")
        let log = root.appendingPathComponent("requests.jsonl")
        let spawned = root.appendingPathComponent("spawned")
        let pipeline = root.appendingPathComponent("test.harn")
        defer {
            let ran = FileManager.default.fileExists(atPath: spawned.path)
            let requested = FileManager.default.fileExists(atPath: log.path)
            FileHandle.standardError.write(Data("BURIN_BARE_ADMISSION spawned=\(ran) requests=\(requested)\n".utf8))
            try? FileManager.default.removeItem(at: root)
        }
        let marker = try SubprocessIntegrationTestSupport.harnStringLiteral(spawned.path)
        try "import pathlib\npathlib.Path(\(marker)).write_text('spawned')\n\(fakeHarnScript())"
            .write(to: script, atomically: true, encoding: .utf8)
        try "fn main(harness: Harness) {}".write(to: pipeline, atomically: true, encoding: .utf8)
        let launcher = HarnRuntimeLauncher(kind: .harn, binaryPath: "/usr/bin/python3")
        let owner = HarnWorkspaceRuntime()
        defer { owner.retire() }
        let config = HarnVMConfig(
            launchArgumentsPrefix: [script.path], extraEnvironment: ["BURIN_FAKE_HARN_LOG": log.path]
        )
        do {
            let lease = try await owner.acquire(launcher: launcher, config: config,
                                                pipelinePath: pipeline.path, projectRoot: root.path, mode: nil)
            _ = try await lease.turn.run(.init(pipelinePath: pipeline.path, task: "do work", projectRoot: root.path))
            XCTFail("bare Harn started an agent without Burin's model overlay")
        } catch HarnVMError.burinAgentRuntimeRequired {
            XCTAssertFalse(FileManager.default.fileExists(atPath: spawned.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: log.path), "no initialize or provider request may cross admission")
        }
    }

    @MainActor
    func testBareHarnCatalogProbeStillLaunchesWithoutCreatingSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bare-catalog-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("runtime.py")
        let log = root.appendingPathComponent("requests.jsonl")
        let logLiteral = try SubprocessIntegrationTestSupport.harnStringLiteral(log.path)
        try "import os\nos.environ['BURIN_FAKE_HARN_LOG'] = \(logLiteral)\n\(fakeHarnScript())"
            .write(to: script, atomically: true, encoding: .utf8)
        let bridge = HarnAgentTurn(launcher: HarnRuntimeLauncher(kind: .harn, binaryPath: "/usr/bin/python3"), config: HarnVMConfig(
            launchArgumentsPrefix: [script.path], extraEnvironment: ["BURIN_FAKE_HARN_LOG": log.path],
            privacyProfilePath: root.appendingPathComponent("privacy.json").path
        )).bridge
        defer { bridge.close() }
        _ = try await bridge.initializeProviderCatalog(pipelinePath: root.appendingPathComponent("test.harn").path)
        XCTAssertNotNil(try readJSONRPCRequest(in: log, method: "initialize"))
        XCTAssertNotNil(try readJSONRPCRequest(in: log, method: HarnProtocolConstants.harnProviderCatalogMethod))
        XCTAssertNil(try readJSONRPCRequest(in: log, method: "session/new"))
        XCTAssertNil(try readJSONRPCRequest(in: log, method: "session/prompt"))
    }

    /// Plain Harn is there, and named as well, and still no chat runs on it.
    func testWithoutBurinsOwnProgramNothingServesAChat() throws {
        let missing = "/missing-burin-runtime-\(UUID().uuidString)"
        let set = [HarnVMBridge.burinRuntimeOverrideEnv: missing, "BURIN_HARN_BINARY": "/usr/bin/true"]
        let previous = set.keys.map { ($0, ProcessInfo.processInfo.environment[$0]) }
        set.forEach { setenv($0.key, $0.value, 1) }
        defer { for (key, value) in previous { if let value { setenv(key, value, 1) } else { unsetenv(key) } } }
        XCTAssertEqual(HarnVMBridge.findHarnBinary(config: HarnVMConfig()), "/usr/bin/true")
        XCTAssertNil(HarnVMBridge.findRuntimeLauncher())
        let message = HarnPromptFailureNotice.ownProgramMissingMessage(isFromSource: true)
        XCTAssertTrue(message.contains("`make swift-build`"), message)
    }

    func testBurinRuntimeServesThroughAcpServe() {
        let launcher = HarnRuntimeLauncher(kind: .burin, binaryPath: "/tmp/burin-cli")
        XCTAssertEqual(
            launcher.acpArguments(pipelinePath: "/pipelines/mode/auto.harn"),
            ["acp-serve", "--app-version", burinVersion(), "/pipelines/mode/auto.harn"]
        )
    }

    /// The mode word is what lets a mode's own `mode_default` row in
    /// `spec/sandbox-profile-mapping.toml` win with no operator flag, so it
    /// has to travel.
    func testBurinRuntimeCarriesTheAgentMode() {
        let launcher = HarnRuntimeLauncher(kind: .burin, binaryPath: "/tmp/burin-cli")
        XCTAssertEqual(
            launcher.acpArguments(pipelinePath: "/auto.harn", mode: "review"),
            ["acp-serve", "--app-version", burinVersion(), "--mode", "review", "/auto.harn"]
        )
    }

    func testBurinRuntimeCarriesTheLanguageOfTheLoginQuestion() {
        let launcher = HarnRuntimeLauncher(kind: .burin, binaryPath: "/tmp/burin-cli")
        XCTAssertEqual(
            launcher.acpArguments(pipelinePath: "/auto.harn", gitHubLoginLanguage: "de"),
            ["acp-serve", "--app-version", burinVersion(), "--github-login", "de", "/auto.harn"]
        )
    }

    /// An empty mode is the resolver's own spelling for "no mode". Sending it
    /// as an empty argv value would make the flag present and meaningless.
    func testAnEmptyModeIsOmittedRatherThanSentBlank() {
        let launcher = HarnRuntimeLauncher(kind: .burin, binaryPath: "/tmp/burin-cli")
        XCTAssertEqual(
            launcher.acpArguments(pipelinePath: "/auto.harn", mode: "   "),
            ["acp-serve", "--app-version", burinVersion(), "/auto.harn"]
        )
    }

    /// The fallback keeps the historical spelling when no bundle was staged.
    func testHarnRuntimeKeepsTheServeAcpSpelling() {
        let launcher = HarnRuntimeLauncher(kind: .harn, binaryPath: "/tmp/harn")
        XCTAssertEqual(
            launcher.acpArguments(pipelinePath: "/auto.harn", mode: "review"),
            ["serve", "acp", "/auto.harn"]
        )
    }

    func testOnlyBareHarnReceivesTheActualWorkspaceConfinementRoot() {
        for kind in [HarnRuntimeLauncher.Kind.harn, .burin] {
            let launcher = HarnRuntimeLauncher(kind: kind, binaryPath: "/tmp/runtime")
            let args = launcher.acpArguments(
                pipelinePath: "/stage/pipelines/mode/auto.harn", workspaceRoot: "/actual/project"
            )
            XCTAssertEqual(
                args,
                kind == .harn
                    ? ["serve", "acp", "--confine-workspace", "/actual/project", "/stage/pipelines/mode/auto.harn"]
                    : ["acp-serve", "--app-version", burinVersion(), "/stage/pipelines/mode/auto.harn"]
            )
            XCTAssertEqual(
                launcher.admittingBundledAssets(in: args, readOnlyPipelinesRoot: "/stage/pipelines"),
                kind == .harn
                    ? ["serve", "acp", "--confine-workspace", "/actual/project",
                       "--read-only-root", "/stage/pipelines", "/stage/pipelines/mode/auto.harn"]
                    : args
            )
        }
    }

    func testOnlyBareHarnReceivesTheStagedPipelineRoot() {
        let harn = HarnRuntimeLauncher(kind: .harn, binaryPath: "/tmp/harn")
        let burin = HarnRuntimeLauncher(kind: .burin, binaryPath: "/tmp/burin-cli")
        let harnArgs = harn.acpArguments(pipelinePath: "/stage/pipelines/mode/auto.harn")
        let burinArgs = burin.acpArguments(pipelinePath: "/stage/pipelines/mode/auto.harn")
        XCTAssertEqual(
            harn.admittingBundledAssets(in: harnArgs, readOnlyPipelinesRoot: "/stage/pipelines"),
            ["serve", "acp", "--read-only-root", "/stage/pipelines", "/stage/pipelines/mode/auto.harn"]
        )
        XCTAssertEqual(harn.admittingBundledAssets(in: harnArgs, readOnlyPipelinesRoot: nil), harnArgs)
        XCTAssertEqual(
            burin.admittingBundledAssets(in: burinArgs, readOnlyPipelinesRoot: "/stage/pipelines"),
            burinArgs
        )
    }
}

extension HarnVMBridgeIntegrationTests {
    @MainActor
    func testStagedBurinAgentResolvesTheCatalogDefaultToolFormat() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        _ = try SubprocessIntegrationTestSupport.requireResolved(HarnVMBridge.findBurinRuntimeBinary(), named: "burin-cli")
        let launcher = try XCTUnwrap(HarnVMBridge.findRuntimeLauncher())
        XCTAssertEqual(launcher.kind, .burin)
        let defaultRoute = try await ProviderRegistry.bundledCatalogRegistry().defaultModel(for: .catalog)
        let route = try XCTUnwrap(defaultRoute)
        let expected = try XCTUnwrap(route.toolFormat, "the default must declare its measured tool format")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("burin-agent-overlay-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pipeline = root.appendingPathComponent("probe.harn")
        let provider = try SubprocessIntegrationTestSupport.harnStringLiteral(route.provider)
        let model = try SubprocessIntegrationTestSupport.harnStringLiteral(route.modelID)
        let format = try SubprocessIntegrationTestSupport.harnStringLiteral(expected)
        try """
        fn main(harness: Harness) {
          const caps = harness.llm.provider_capabilities(\(provider), \(model))
          assert(caps.preferred_tool_format == \(format), "Burin model overlay missing")
          harness.stdio.println("BURIN_AGENT_OVERLAY_FIRED")
        }
        """.write(to: pipeline, atomically: true, encoding: .utf8)
        let owner = HarnWorkspaceRuntime()
        let lease = try await owner.acquire(launcher: launcher, config: HarnVMConfig(
            timeoutSeconds: 30, privacyProfilePath: root.appendingPathComponent("privacy.json").path
        ), pipelinePath: pipeline.path, projectRoot: root.path, mode: nil)
        let bridge = lease.turn.bridge
        defer { owner.release(lease); owner.retire() }
        let output = MutexBox(initialState: "")
        bridge.onNotification = { method, params in
            if method == "session/update", let text = params?["update"]?["content"]?["text"]?.stringValue {
                output.withLock { $0 += text }
            }
        }
        try await bridge.start(pipelinePath: pipeline.path, task: "resolve the default route", projectRoot: root.path)
        XCTAssertNotNil(bridge.sessionId)
        XCTAssertTrue(output.withLock { $0.contains("BURIN_AGENT_OVERLAY_FIRED") }, bridge.stderrOutput)
        FileHandle.standardError.write(Data("BURIN_AGENT_OVERLAY provider=\(route.provider) model=\(route.modelID) format=\(expected)\n".utf8))
    }
}
