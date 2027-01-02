import XCTest
import CBurinConfigFile
@testable import BurinCore

final class HarnAgentTurnTests: XCTestCase {
    @MainActor
    func testInteractivePromptOutlivesTheTransportDeadlineAndCompletes() async throws {
        let clock = ManualHarnDeadlineClock()
        let release = AsyncStream<Void>.makeStream()
        let fixture = try makeTurnFixture(warmHost: true, initializationDelay: 2, timeoutSeconds: 1,
                                          turnLifetime: .interactive, deadlineClock: clock.clock)
        defer {
            clock.close()
            release.continuation.finish()
            fixture.turn.bridge.close()
            try? FileManager.default.removeItem(at: fixture.root)
        }
        let reached = expectation(description: "actual host question callback")
        fixture.turn.bridge.onRequest = { request in
            XCTAssertEqual(request.params?.objectValue?["name"]?.stringValue, "warm_test")
            reached.fulfill()
            for await _ in release.stream { break }
            return .string("answered after the transport deadline")
        }
        let task = Task {
            try await fixture.turn.run(.init(pipelinePath: fixture.pipeline.path,
                                             task: "wait for the answer", projectRoot: fixture.root.path))
        }
        await fulfillment(of: [reached], timeout: 10)
        XCTAssertEqual(clock.timeouts(for: .request("initialize")), [1])
        XCTAssertTrue(clock.timeouts(for: .request("session/prompt")).isEmpty)
        XCTAssertTrue(clock.timeouts(for: .turn).isEmpty)
        XCTAssertGreaterThan(clock.expireRequests(), 0)
        release.continuation.finish()
        let receipt = try await task.value
        XCTAssertTrue(receipt.completedNaturally)
        XCTAssertEqual(receipt.goalOutcome?["kind"]?.stringValue, "not_achieved")
        XCTAssertEqual(receipt.promptStopReason, "end_turn")
    }

    @MainActor
    func testInteractivePromptStillAcceptsStopAfterTheTransportDeadline() async throws {
        let clock = ManualHarnDeadlineClock()
        let release = AsyncStream<Void>.makeStream()
        let fixture = try makeTurnFixture(keepsRuntimeAlive: true, warmHost: true, initializationDelay: 2,
                                          timeoutSeconds: 1, turnLifetime: .interactive, deadlineClock: clock.clock)
        defer {
            clock.close()
            release.continuation.finish()
            fixture.turn.bridge.close()
            try? FileManager.default.removeItem(at: fixture.root)
        }
        let reached = expectation(description: "interactive turn reached its actual host callback")
        fixture.turn.bridge.onRequest = { _ in
            reached.fulfill()
            for await _ in release.stream { break }
            return .null
        }
        let task = Task {
            try await fixture.turn.run(.init(pipelinePath: fixture.pipeline.path, task: "waiting for stop", projectRoot: fixture.root.path))
        }
        await fulfillment(of: [reached], timeout: 10)
        XCTAssertEqual(clock.timeouts(for: .request("initialize")), [1])
        XCTAssertTrue(clock.timeouts(for: .request("session/prompt")).isEmpty)
        XCTAssertTrue(clock.timeouts(for: .turn).isEmpty)
        XCTAssertGreaterThan(clock.expireRequests(), 0)
        XCTAssertTrue(fixture.turn.bridge.isPromptRequestPending)
        fixture.turn.cancel()
        let receipt = try await task.value
        XCTAssertEqual(receipt.terminal?.kind, .userCancelled)
        XCTAssertFalse(receipt.completedNaturally)
    }

    @MainActor
    func testBoundedPromptStillEnforcesTheTurnDeadline() async throws {
        let clock = ManualHarnDeadlineClock()
        let hostReply = AsyncStream<Void>.makeStream()
        let releaseIncomingQueue = DispatchSemaphore(value: 0)
        let fixture = try makeTurnFixture(warmHost: true, initializationDelay: 2, timeoutSeconds: 1,
                                          deadlineClock: clock.clock)
        defer {
            clock.close()
            releaseIncomingQueue.signal()
            hostReply.continuation.finish()
            fixture.turn.bridge.close()
            try? FileManager.default.removeItem(at: fixture.root)
        }
        let reached = expectation(description: "bounded turn reached its actual host callback")
        let settled = expectation(description: "bounded turn settled after its deadline")
        fixture.turn.bridge.onRequest = { request in
            XCTAssertEqual(request.params?.objectValue?["name"]?.stringValue, "warm_test")
            reached.fulfill()
            for await _ in hostReply.stream {}
            return .null
        }
        let task = Task {
            do {
                _ = try await fixture.turn.run(.init(pipelinePath: fixture.pipeline.path,
                                                     task: "bounded work", projectRoot: fixture.root.path))
                XCTFail("a bounded turn outlived its deadline")
            } catch {
                XCTAssertFalse(fixture.turn.bridge.isRunning)
            }
            settled.fulfill()
        }
        await fulfillment(of: [reached], timeout: 10)
        XCTAssertEqual(clock.timeouts(for: .turn), [1])
        XCTAssertEqual(clock.timeouts(for: .request("session/prompt")), [1])
        XCTAssertTrue(fixture.turn.bridge.isRunning)
        XCTAssertFalse(fixture.turn.bridge.stderrOutput.contains("timeout after"))
        let incomingQueueHeld = expectation(description: "incoming message work is held")
        fixture.turn.bridge.serialQueue.async {
            incomingQueueHeld.fulfill()
            releaseIncomingQueue.wait()
        }
        await fulfillment(of: [incomingQueueHeld], timeout: 5)
        XCTAssertEqual(clock.expireTurn(), 1)
        let processStopped = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !fixture.turn.bridge.isRunning
        }, object: nil)
        await fulfillment(of: [processStopped], timeout: 5)
        releaseIncomingQueue.signal()
        await fulfillment(of: [settled], timeout: 5)
        hostReply.continuation.finish()
        await task.value
        XCTAssertTrue(fixture.turn.bridge.turnAdmission.isRetired)
        let diagnostic = "[harn-vm] timeout after 1s — sending SIGINT to flush state"
        XCTAssertEqual(fixture.turn.bridge.stderrOutput.components(separatedBy: diagnostic).count - 1, 1)
    }

    @MainActor
    func testRealBoundedDeadlineStopsSlowStartup() async throws {
        let expirations = MutexBox(initialState: [HarnDeadlineClock.Scope]())
        let clock = HarnDeadlineClock { seconds, scope, fire in
            HarnDeadlineClock.system.schedule(seconds, scope) {
                expirations.withLock { $0.append(scope) }
                fire()
            }
        }
        let fixture = try makeTurnFixture(initializationDelay: 2, timeoutSeconds: 1, deadlineClock: clock)
        defer { fixture.turn.bridge.close(); try? FileManager.default.removeItem(at: fixture.root) }
        do {
            _ = try await fixture.turn.run(.init(pipelinePath: fixture.pipeline.path,
                                                 task: "bounded work", projectRoot: fixture.root.path))
            XCTFail("a bounded turn outlived its deadline")
        } catch {
            XCTAssertFalse(fixture.turn.bridge.isRunning)
        }
        XCTAssertTrue(fixture.turn.bridge.turnAdmission.isRetired)
        XCTAssertTrue(expirations.withLock { $0.contains(.turn) || $0.contains(.request("initialize")) })
        XCTAssertNil(try readJSONRPCRequest(in: fixture.log, method: "session/prompt"))
    }
}

extension HarnAgentTurnTests {
    @MainActor
    func testWarmCancellationKillsAChildThatIgnoresTerminationAfterGrace() async throws {
        let clock = ManualHarnDeadlineClock()
        let fixture = try makeTurnFixture(blockPrompt: true, keepsRuntimeAlive: true,
                                          ignoresTermination: true, turnLifetime: .interactive,
                                          deadlineClock: clock.clock)
        let bridge = fixture.turn.bridge
        defer {
            clock.close()
            bridge.close()
            try? FileManager.default.removeItem(at: fixture.root)
        }
        let dispatched = expectation(description: "warm prompt dispatched")
        let task = Task {
            try await fixture.turn.run(.init(
                pipelinePath: fixture.pipeline.path, task: "ignore stop", projectRoot: fixture.root.path,
                onPromptDispatched: { dispatched.fulfill() }
            ))
        }
        await fulfillment(of: [dispatched], timeout: 10)
        // A reply proves the child consumed the prompt and installed its signal handler.
        _ = try await bridge.sendRequest(method: "fixture/drain", params: .object([:]))
        fixture.turn.cancel()
        _ = try await bridge.sendRequest(method: "fixture/drain", params: .object([:]))
        XCTAssertEqual(clock.timeouts(for: .cancellationGrace), [5])
        XCTAssertEqual(clock.expireCancellationKill(), 0, "hard kill must not precede termination")
        guard clock.expireCancellationGrace() == 1 else {
            bridge.close()
            _ = await task.result
            return XCTFail("cancellation never armed its grace deadline")
        }
        // The serial queue processes escalation before this request is admitted.
        _ = try? await bridge.sendRequest(method: "fixture/drain", params: .object([:]))
        XCTAssertTrue(bridge.isRunning, "the fixture ignores SIGTERM")
        XCTAssertTrue(bridge.turnAdmission.isRetired)
        XCTAssertEqual(clock.timeouts(for: .cancellationKill), [3])
        XCTAssertEqual(clock.expireCancellationKill(), 1)
        let exitCode = await bridge.waitForExit(timeout: 5)
        XCTAssertEqual(exitCode, SIGKILL)
        XCTAssertFalse(bridge.isRunning)
        let result = await task.result
        if case .success(let receipt) = result { XCTAssertFalse(receipt.completedNaturally) }
    }

    @MainActor
    func testSystemClockExpiresAnUnansweredPromptRequest() async throws {
        let fixture = try makeTurnFixture(blockPrompt: true)
        defer {
            fixture.turn.bridge.close()
            try? FileManager.default.removeItem(at: fixture.root)
        }
        let bridge = fixture.turn.bridge
        try bridge.turnAdmission.begin()
        let policy = try bridge.launchProcessSynchronously(args: [], purpose: .agent)
        try await bridge.initializeAgent()
        let session = try await bridge.createSession(cwd: fixture.root.path, environmentPolicy: policy)
        let sessionID = try XCTUnwrap(session.objectValue?["sessionId"]?.stringValue)
        let started = ContinuousClock.now
        do {
            _ = try await bridge.sendRequest(method: "session/prompt", params: .object([
                "sessionId": .string(sessionID),
                "messageId": .string(UUID().uuidString),
                "prompt": .array(HarnVMBridge.sessionPromptBlocks(task: "wait"))
            ]), timeout: 1)
            XCTFail("an unanswered prompt request outlived its deadline")
        } catch {
            guard case HarnVMError.processExitedWithError(let code, let stderr) = error else {
                return XCTFail("unexpected request failure: \(error)")
            }
            XCTAssertEqual(code, -1)
            XCTAssertEqual(stderr, "Timed out waiting 1s for Harn response to session/prompt")
        }
        XCTAssertGreaterThanOrEqual(started.duration(to: .now), .seconds(1))
        XCTAssertNotNil(try readJSONRPCRequest(in: fixture.log, method: "session/prompt"))
        let exitCode = await bridge.waitForExit(timeout: 5)
        XCTAssertNotEqual(exitCode, -1)
        XCTAssertFalse(bridge.isRunning)
    }

    @MainActor
    func testRequestWithoutRunningTransportIsNotUserCancellation() async throws {
        let fixture = try makeTurnFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        do {
            _ = try await fixture.turn.bridge.sendRequest(method: "initialize", params: .object([:]))
            XCTFail("unstarted transport accepted a request")
        } catch let error as POSIXError {
            XCTAssertEqual(error.code, .EPIPE)
        }
        XCTAssertFalse(fixture.turn.bridge.isRunning)
        XCTAssertFalse(fixture.turn.bridge.turnAdmission.isRetired)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.log.path))
    }

    @MainActor
    func testRequestEncodingFailurePreservesTransportCauseAndSettlesCaller() async throws {
        let fixture = try makeTurnFixture()
        defer {
            fixture.turn.bridge.close()
            try? FileManager.default.removeItem(at: fixture.root)
        }
        let bridge = fixture.turn.bridge
        try bridge.turnAdmission.begin()
        _ = try bridge.launchProcessSynchronously(args: [], purpose: .agent)
        try await bridge.initializeAgent()
        do {
            _ = try await bridge.sendRequest(method: "session/prompt", params: .double(.nan))
            XCTFail("invalid JSON number was dispatched")
        } catch {
            guard case EncodingError.invalidValue = error else {
                return XCTFail("transport cause was replaced: \(error)")
            }
        }
        XCTAssertNil(try readJSONRPCRequest(in: fixture.log, method: "session/prompt"))
        XCTAssertTrue(bridge.isRunning)
        XCTAssertFalse(bridge.turnAdmission.isRetired)
        bridge.close()
        _ = await bridge.waitForExit(timeout: 5)
    }

    @MainActor
    func testStopBeforeLaunchRefusesExecutableAndPromptDispatch() async throws {
        let fixture = try makeTurnFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let bridge = fixture.turn.bridge
        try bridge.turnAdmission.begin()
        bridge.cancel()
        XCTAssertThrowsError(try bridge.launchProcessSynchronously(args: [], purpose: .agent))
        XCTAssertFalse(bridge.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.log.path))
        do {
            _ = try await bridge.sendRequest(method: "session/prompt", params: .object([:]))
            XCTFail("a stopped prelaunch turn dispatched a prompt")
        } catch {
            XCTAssertTrue(bridge.turnAdmission.isRetired)
        }
    }

    @MainActor
    func testDeadlineBeforeLaunchRefusesExecutableWithoutSendingSignal() throws {
        let fixture = try makeTurnFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let bridge = fixture.turn.bridge
        try bridge.turnAdmission.begin()
        let turnID = try XCTUnwrap(bridge.turnAdmission.currentID)
        XCTAssertFalse(bridge.signalActiveTurn(turnID, signal: SIGINT))
        XCTAssertTrue(bridge.turnAdmission.isRetired)
        XCTAssertThrowsError(try bridge.launchProcessSynchronously(args: [], purpose: .agent))
        XCTAssertFalse(bridge.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.log.path))
    }

    @MainActor
    func testUnstoppedAdmissionLaunchesAndReachesInitialize() async throws {
        let fixture = try makeTurnFixture()
        defer {
            fixture.turn.bridge.close()
            try? FileManager.default.removeItem(at: fixture.root)
        }
        let bridge = fixture.turn.bridge
        try bridge.turnAdmission.begin()
        _ = try bridge.launchProcessSynchronously(args: [], purpose: .agent)
        try await bridge.initializeAgent()
        XCTAssertNotNil(try readJSONRPCRequest(in: fixture.log, method: "initialize"))
        bridge.close()
        _ = await bridge.waitForExit(timeout: 5)
    }

    @MainActor
    func testInitializeRequestsGeneratedHarnSessionFeedback() async throws {
        let fixture = try makeTurnFixture()
        defer {
            fixture.turn.bridge.close()
            try? FileManager.default.removeItem(at: fixture.root)
        }
        let bridge = fixture.turn.bridge
        try bridge.turnAdmission.begin()
        _ = try bridge.launchProcessSynchronously(args: [], purpose: .agent)
        try await bridge.initializeAgent()
        let request = try XCTUnwrap(readJSONRPCRequest(in: fixture.log, method: "initialize"))
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        let capabilities = try XCTUnwrap(params["clientCapabilities"] as? [String: Any])
        let meta = try XCTUnwrap(capabilities["_meta"] as? [String: Any])
        let harn = try XCTUnwrap(meta["harn"] as? [String: Any])
        let requested = try XCTUnwrap(harn["sessionUpdateExtensions"] as? [String])
        XCTAssertFalse(requested.isEmpty)
        XCTAssertEqual(Set(requested), Set(HarnACPSessionUpdate.allCases.map(\.rawValue)))
        XCTAssertTrue(requested.contains("log"))
        XCTAssertTrue(requested.contains("user_message"))
        bridge.close()
        _ = await bridge.waitForExit(timeout: 5)
    }

    @MainActor
    func testWorkspaceLaunchUsesCapturedEnvironmentAfterAmbientChange() async throws {
        let fixture = try makeTurnFixture(keepsRuntimeAlive: true, warmHost: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let key = "BURIN_TEST_RUNTIME_CAPTURE_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        XCTAssertNil(getenv(key))
        setenv(key, "captured", 1)
        defer { unsetenv(key) }
        let witness = fixture.root.appendingPathComponent("captured-environment.json")
        let script = fixture.root.appendingPathComponent("fake-harn.py")
        let prelude = "import os, json\nwith open(\"\(witness.path)\", \"w\") as witness:\n    json.dump(os.environ.get(\"\(key)\"), witness)\n"
        try (prelude + fakeHarnScript()).write(to: script, atomically: true, encoding: .utf8)
        let owner = HarnWorkspaceRuntime()
        defer { owner.retire() }
        let launcher = HarnRuntimeLauncher(kind: .burin, binaryPath: "/usr/bin/python3")
        let first = try await owner.acquire(launcher: launcher, config: fixture.config,
                                            pipelinePath: fixture.pipeline.path, projectRoot: fixture.root.path, mode: nil)
        setenv(key, "changed-after-admission", 1)
        _ = try await first.turn.run(.init(pipelinePath: fixture.pipeline.path,
                                           task: "captured-inputs", projectRoot: fixture.root.path))
        XCTAssertEqual(try JSONDecoder().decode(String.self, from: Data(contentsOf: witness)), "captured")
        owner.release(first)
        let next = try await owner.acquire(launcher: launcher, config: fixture.config,
                                           pipelinePath: fixture.pipeline.path, projectRoot: fixture.root.path, mode: nil)
        XCTAssertFalse(next.turn === first.turn)
        _ = await first.turn.bridge.waitForExit(timeout: 5)
        _ = try await next.turn.run(.init(pipelinePath: fixture.pipeline.path,
                                          task: "new-inputs", projectRoot: fixture.root.path))
        XCTAssertEqual(try JSONDecoder().decode(String.self, from: Data(contentsOf: witness)), "changed-after-admission")
        owner.release(next)
        owner.retire()
        _ = await next.turn.bridge.waitForExit(timeout: 5)
    }

    /// The runtime outlives a message, so the next one must not inherit the
    /// access of a folder whose trust has changed in between.
    @MainActor
    func testAWarmRuntimeIsReplacedWhenFolderTrustChanges() async throws {
        let fixture = try makeTurnFixture(keepsRuntimeAlive: true, warmHost: true)
        let store = WorkspaceTrustStore.shared
        defer {
            store.forget(projectRoot: fixture.root.path)
            try? FileManager.default.removeItem(at: fixture.root)
        }
        let witness = fixture.root.appendingPathComponent("limits.json")
        let prelude = "import os, json\nwith open(\"\(witness.path)\", \"w\") as witness:\n    json.dump(os.environ.get(\"BURIN_GIT_READ_ONLY\", \"none\"), witness)\n"
        try (prelude + fakeHarnScript()).write(
            to: fixture.root.appendingPathComponent("fake-harn.py"), atomically: true, encoding: .utf8
        )
        let owner = HarnWorkspaceRuntime()
        defer { owner.retire() }
        func message(_ task: String) async throws -> HarnAgentTurn {
            let lease = try await owner.acquire(
                launcher: HarnRuntimeLauncher(kind: .burin, binaryPath: "/usr/bin/python3"), config: fixture.config,
                pipelinePath: fixture.pipeline.path, projectRoot: fixture.root.path, mode: nil
            )
            defer { owner.release(lease) }
            _ = try await lease.turn.run(.init(pipelinePath: fixture.pipeline.path, task: task, projectRoot: fixture.root.path))
            return lease.turn
        }
        func limits() throws -> String { try JSONDecoder().decode(String.self, from: Data(contentsOf: witness)) }

        // Whatever this process already sets for Git is what comes back later.
        let inherited = ProcessInfo.processInfo.environment["GIT_CONFIG_COUNT"] ?? "0"
        let untrusted = try await message("one")
        XCTAssertEqual(try limits(), inherited)
        let again = try await message("two")
        XCTAssertTrue(again === untrusted, "Nothing changed, so the runtime stays warm.")
        XCTAssertFalse(untrusted.bridge.outlivesFolderTrust)

        store.setTrustLevel(.trusted, forProjectRoot: fixture.root.path)
        let trusted = try await message("three")
        XCTAssertFalse(trusted === untrusted)
        XCTAssertEqual(try limits(), "none")
        XCTAssertFalse(trusted.bridge.outlivesFolderTrust)

        store.setTrustLevel(.untrusted, forProjectRoot: fixture.root.path)
        XCTAssertTrue(trusted.bridge.outlivesFolderTrust)
        let limited = try await message("four")
        XCTAssertFalse(limited === trusted)
        XCTAssertEqual(try limits(), inherited)
        owner.retire()
        for turn in [untrusted, trusted, limited] { _ = await turn.bridge.waitForExit(timeout: 5) }
    }

    @MainActor
    func testAtomicExecutableReplacementWithSameSizeAndDateRetiresWarmRuntime() async throws {
        let fixture = try makeTurnFixture(keepsRuntimeAlive: true, warmHost: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let executable = fixture.root.appendingPathComponent("runtime")
        let replacement = fixture.root.appendingPathComponent("replacement")
        let contents = "#!/bin/sh\nexec /usr/bin/python3 \"$@\"\n"
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        for path in [executable, replacement] {
            try contents.write(to: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755, .modificationDate: date],
                                                  ofItemAtPath: path.path)
        }
        let owner = HarnWorkspaceRuntime()
        defer { owner.retire() }
        let launcher = HarnRuntimeLauncher(kind: .burin, binaryPath: executable.path)
        let first = try await owner.acquire(launcher: launcher, config: fixture.config,
                                            pipelinePath: fixture.pipeline.path, projectRoot: fixture.root.path, mode: nil)
        _ = try await first.turn.run(.init(pipelinePath: fixture.pipeline.path,
                                           task: "before-replacement", projectRoot: fixture.root.path))
        owner.release(first)
        let before = try FileManager.default.attributesOfItem(atPath: executable.path)
        let replacementStatus = replacement.path.withCString { source in
            executable.path.withCString { destination in
                burin_config_file_atomic_replace(source, destination)
            }
        }
        XCTAssertEqual(replacementStatus, 0)
        guard replacementStatus == 0 else { return }
        let after = try FileManager.default.attributesOfItem(atPath: executable.path)
        XCTAssertEqual(try XCTUnwrap(before[.size] as? UInt64), try XCTUnwrap(after[.size] as? UInt64))
        XCTAssertEqual(try XCTUnwrap(before[.modificationDate] as? Date), try XCTUnwrap(after[.modificationDate] as? Date))
        XCTAssertNotEqual(try XCTUnwrap(before[.systemFileNumber] as? UInt64), try XCTUnwrap(after[.systemFileNumber] as? UInt64))
        let next = try await owner.acquire(launcher: launcher, config: fixture.config,
                                           pipelinePath: fixture.pipeline.path, projectRoot: fixture.root.path, mode: nil)
        XCTAssertFalse(next.turn === first.turn)
        _ = await first.turn.bridge.waitForExit(timeout: 5)
        let receipt = try await next.turn.run(.init(pipelinePath: fixture.pipeline.path,
                                                   task: "after-replacement", projectRoot: fixture.root.path))
        XCTAssertTrue(receipt.completedNaturally)
        owner.release(next)
        owner.retire()
        _ = await next.turn.bridge.waitForExit(timeout: 5)
    }

    @MainActor
    func testWarmRuntimeInitializesOnceButClosesEachTurnSession() async throws {
        let fixture = try makeTurnFixture(keepsRuntimeAlive: true, warmHost: true)
        defer {
            fixture.turn.bridge.close()
            try? FileManager.default.removeItem(at: fixture.root)
        }
        let calls = MutexBox(initialState: [String]())
        for task in ["first", "second"] {
            fixture.turn.bridge.onRequest = { _ in
                calls.withLock { $0.append(task) }
                return .null
            }
            fixture.turn.bridge.onNotification = { _, _ in }
            let receipt = try await fixture.turn.run(.init(
                pipelinePath: fixture.pipeline.path, task: task, projectRoot: fixture.root.path
            ))
            XCTAssertTrue(receipt.completedNaturally)
            XCTAssertEqual(receipt.goalOutcome?["kind"]?.stringValue, "not_achieved")
            XCTAssertTrue(fixture.turn.bridge.isReusable)
            XCTAssertNil(fixture.turn.bridge.onRequest)
            XCTAssertNil(fixture.turn.bridge.onNotification)
        }
        let requests = try loggedRequests(fixture.log)
        XCTAssertEqual(calls.withLock { $0 }, ["first", "second"])
        XCTAssertEqual(requests.filter { $0["method"] as? String == "initialize" }.count, 1)
        XCTAssertEqual(requests.filter { $0["method"] as? String == "_harn/providerCatalog" }.count, 1)
        XCTAssertEqual(requests.filter { $0["method"] as? String == "session/prompt" }.count, 2)
        let closes = requests.filter { $0["method"] as? String == "session/close" }
        XCTAssertEqual(closes.count, 2)
        XCTAssertEqual((closes.first?["params"] as? [String: Any])?["sessionId"] as? String, "fake-session")
        XCTAssertEqual((closes.last?["params"] as? [String: Any])?["sessionId"] as? String, "fake-session-2")
        fixture.turn.bridge.close()
        _ = await fixture.turn.bridge.waitForExit(timeout: 5)
    }

    @MainActor
    func testCooperativeStopDoesNotTerminateTheFollowingSlowTurn() async throws {
        let fixture = try makeTurnFixture(keepsRuntimeAlive: true, cooperativeStop: true)
        defer {
            fixture.turn.bridge.close()
            try? FileManager.default.removeItem(at: fixture.root)
        }
        let stopped = try await fixture.turn.run(.init(
            pipelinePath: fixture.pipeline.path, task: "stop-first", projectRoot: fixture.root.path,
            onPromptDispatched: { fixture.turn.cancel() }
        ))
        XCTAssertEqual(stopped.terminal?.kind, .userCancelled)
        XCTAssertTrue(fixture.turn.bridge.isReusable)
        // The next prompt remains active past both old escalation deadlines.
        let next = try await fixture.turn.run(.init(
            pipelinePath: fixture.pipeline.path, task: "slow-next", projectRoot: fixture.root.path
        ))
        XCTAssertTrue(next.completedNaturally)
        XCTAssertTrue(fixture.turn.bridge.isReusable)
        XCTAssertEqual(try loggedRequests(fixture.log).filter { $0["method"] as? String == "initialize" }.count, 1)
        fixture.turn.bridge.close()
        _ = await fixture.turn.bridge.waitForExit(timeout: 5)
    }

    private func loggedRequests(_ url: URL) throws -> [[String: Any]] {
        try readFakeHarnLog(in: url)
    }

    @MainActor
    func testWarmIngressRejectsStaleMalformedAndIdleTrafficButAdmitsCurrentTurn() async throws {
        try await verifyWarmIngress(reusesSession: false)
    }

    @MainActor
    func testSameSessionWarmIngressRequiresTheCurrentPromptIdentity() async throws {
        try await verifyWarmIngress(reusesSession: true)
    }

    @MainActor
    private func verifyWarmIngress(reusesSession: Bool) async throws {
        let fixture = try makeTurnFixture(keepsRuntimeAlive: true, warmHost: true, warmIngress: true,
                                          reusesSession: reusesSession)
        defer {
            fixture.turn.bridge.close()
            try? FileManager.default.removeItem(at: fixture.root)
        }
        let events = MutexBox(initialState: [String]())
        let callbacks = MutexBox(initialState: [String]())
        let diagnostics = MutexBox(initialState: 0)
        let declarations = MutexBox(initialState: 0)
        let extensions = MutexBox(initialState: [String]())
        for task in ["first", "second"] {
            fixture.turn.bridge.onRequest = { request in
                if request.method == "host/capabilities" {
                    declarations.withLock { $0 += 1 }
                } else {
                    callbacks.withLock { $0.append("\(task):\(request.method)") }
                }
                return .null
            }
            fixture.turn.bridge.onNotification = { method, params in
                if method == HarnProtocolConstants.harnAgentEventMethod {
                    events.withLock {
                        $0.append(HarnAgentEventParams(params)?.metadata["message"]?.stringValue ?? "malformed")
                    }
                } else if method == "log" {
                    diagnostics.withLock { $0 += 1 }
                } else {
                    extensions.withLock { $0.append(method) }
                }
            }
            if task == "second" {
                // Rebind the new host while idle, before start admits a turn.
                fixture.turn.bridge.sendNotification(method: "fixture/idle", params: .object([:]))
                for _ in 0..<200 {
                    if try loggedRequests(fixture.log).contains(where: { ($0["id"] as? Int) == 8802 }) { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                let replies = try loggedRequests(fixture.log).filter { [8801, 8802].contains($0["id"] as? Int ?? 0) }
                XCTAssertEqual(replies.count, 2, "both idle request refusals must reach the runtime")
                XCTAssertTrue(replies.allSatisfy { $0["error"] != nil })
                XCTAssertEqual(callbacks.withLock { $0.sorted() }, [
                    "first:builtin_call", "first:host/call", "first:session/request_permission", "first:skill/match"
                ])
                XCTAssertEqual(diagnostics.withLock { $0 }, 1, "idle process diagnostics remain admitted")
            }
            let receipt = try await fixture.turn.run(.init(pipelinePath: fixture.pipeline.path,
                                                          task: task, projectRoot: fixture.root.path))
            XCTAssertTrue(receipt.completedNaturally)
        }
        XCTAssertEqual(declarations.withLock { $0 }, 3, "one global and two current prompt declarations work")
        XCTAssertEqual(callbacks.withLock { $0.sorted() }, [
            "first:builtin_call", "first:host/call", "first:session/request_permission", "first:skill/match",
            "second:builtin_call", "second:host/call", "second:session/request_permission", "second:skill/match"
        ])
        let late = try loggedRequests(fixture.log).filter { (8811...8814).contains($0["id"] as? Int ?? 0) }
        XCTAssertEqual(late.count, 4, "every late legacy request must reach the refusal boundary")
        XCTAssertTrue(late.allSatisfy { $0["error"] != nil })
        let oldPrompt = try loggedRequests(fixture.log).filter { (8831...8838).contains($0["id"] as? Int ?? 0) }
        XCTAssertEqual(oldPrompt.count, 8, "same-session old or missing prompt callbacks reach refusal")
        XCTAssertTrue(oldPrompt.allSatisfy { $0["error"] != nil })
        let prompts = try loggedRequests(fixture.log).filter { ($0["method"] as? String) == "session/prompt" }
        let identities = prompts.compactMap { ($0["params"] as? [String: Any])?["messageId"] as? String }
        XCTAssertEqual(Set(identities).count, 2, "omitted caller IDs become distinct per-attempt correlations")
        XCTAssertTrue(identities.allSatisfy { !$0.isEmpty })
        XCTAssertEqual(extensions.withLock { $0 }, [
            "session/update", "session/update", "flow/slice_updated", "harn.hitl.requested",
            "session/update", "session/update", "flow/slice_updated", "harn.hitl.requested"
        ])
        XCTAssertEqual(events.withLock { $0 }, ["current-1", "current-2"])
        fixture.turn.bridge.close()
        _ = await fixture.turn.bridge.waitForExit(timeout: 5)
    }

    @MainActor
    func testOldTurnTimeoutCannotSignalTheNextTurn() async throws {
        let fixture = try makeTurnFixture(keepsRuntimeAlive: true, timeoutSeconds: 4, secondPromptDelay: 3)
        defer {
            fixture.turn.bridge.close()
            try? FileManager.default.removeItem(at: fixture.root)
        }
        let first = try await fixture.turn.run(.init(pipelinePath: fixture.pipeline.path,
                                                    task: "first", projectRoot: fixture.root.path))
        XCTAssertTrue(first.completedNaturally)
        try await Task.sleep(for: .seconds(2))
        // Cross the first turn's four-second deadline while the second prompt
        // is active, but finish before the second turn's own deadline.
        let next = try await fixture.turn.run(.init(pipelinePath: fixture.pipeline.path,
                                                   task: "second", projectRoot: fixture.root.path))
        XCTAssertTrue(next.completedNaturally)
        XCTAssertTrue(fixture.turn.bridge.isReusable)
        fixture.turn.bridge.close()
        _ = await fixture.turn.bridge.waitForExit(timeout: 5)
    }

    /// Each window owns one runtime process. A tool server started in it is out
    /// of reach of another window, and of the next project in the same window.
    @MainActor
    func testProjectsNeverShareARuntimeProcess() async throws {
        let fixture = try makeTurnFixture(keepsRuntimeAlive: true, warmHost: true)
        let first = fixture.root.appendingPathComponent("first").path
        let second = fixture.root.appendingPathComponent("second").path
        for folder in [first, second] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        let started = fixture.root.appendingPathComponent("started.txt")
        let prelude = "import os\nwith open(\"\(started.path)\", \"a\") as log:\n    log.write(f\"{os.getpid()}\\n\")\n"
        try (prelude + fakeHarnScript()).write(
            to: fixture.root.appendingPathComponent("fake-harn.py"), atomically: true, encoding: .utf8
        )
        let window = HarnWorkspaceRuntime()
        let otherWindow = HarnWorkspaceRuntime()
        defer {
            for owner in [window, otherWindow] { owner.retire() }
            try? FileManager.default.removeItem(at: fixture.root)
        }
        // Only the project differs between the calls.
        func message(_ owner: HarnWorkspaceRuntime, in project: String) async throws -> HarnAgentTurn {
            let lease = try await owner.acquire(
                launcher: HarnRuntimeLauncher(kind: .burin, binaryPath: "/usr/bin/python3"), config: fixture.config,
                pipelinePath: fixture.pipeline.path, projectRoot: project, mode: nil
            )
            defer { owner.release(lease) }
            _ = try await lease.turn.run(.init(pipelinePath: fixture.pipeline.path, task: "one", projectRoot: project))
            return lease.turn
        }
        func processes() throws -> [Substring] {
            try String(contentsOf: started, encoding: .utf8).split(separator: "\n")
        }

        let original = try await message(window, in: first)
        _ = try await message(otherWindow, in: second)
        XCTAssertEqual(Set(try processes()).count, 2, "two windows, two processes")
        _ = try await message(window, in: first)
        _ = try await message(otherWindow, in: second)
        XCTAssertEqual(try processes().count, 2, "each window keeps its own")

        let moved = try await message(window, in: second)
        XCTAssertEqual(Set(try processes()).count, 3, "another project in the window starts afresh")
        _ = await original.bridge.waitForExit(timeout: 5)
        XCTAssertFalse(original.bridge.isRunning)
        for owner in [window, otherWindow] { owner.retire() }
        _ = await moved.bridge.waitForExit(timeout: 5)
    }

    @MainActor
    func testWorkspaceOwnerReusesCompatibleRuntimeAndRetiresNarrowedAuthority() async throws {
        let fixture = try makeTurnFixture()
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: fixture.root.path)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let owner = HarnWorkspaceRuntime()
        defer { owner.retire() }
        let launcher = HarnRuntimeLauncher(kind: .burin, binaryPath: "/usr/bin/python3")
        let first = try await owner.acquire(launcher: launcher, config: fixture.config,
                                            pipelinePath: fixture.pipeline.path, projectRoot: fixture.root.path, mode: nil)
        _ = try await first.turn.run(.init(pipelinePath: fixture.pipeline.path,
                                           task: "inherited", projectRoot: fixture.root.path))
        owner.release(first)
        let same = try await owner.acquire(launcher: launcher, config: fixture.config,
                                           pipelinePath: fixture.pipeline.path, projectRoot: fixture.root.path, mode: nil)
        XCTAssertTrue(same.turn === first.turn)
        owner.release(same)
        var isolated = fixture.config
        isolated.sessionEnvironmentPolicy = .isolated
        let narrowed = try await owner.acquire(launcher: launcher, config: isolated,
                                               pipelinePath: fixture.pipeline.path, projectRoot: fixture.root.path, mode: nil)
        XCTAssertFalse(narrowed.turn === first.turn)
        _ = await first.turn.bridge.waitForExit(timeout: 5)
        let receipt = try await narrowed.turn.run(.init(pipelinePath: fixture.pipeline.path,
                                                       task: "isolated", projectRoot: fixture.root.path))
        XCTAssertTrue(receipt.completedNaturally)
        let sessions = try loggedRequests(fixture.log).filter { $0["method"] as? String == "session/new" }
        let params = try XCTUnwrap(sessions.last?["params"] as? [String: Any])
        let policy = try XCTUnwrap(params["environmentPolicy"] as? [String: Any])
        let grants = try XCTUnwrap(policy["grants"] as? [[String: Any]])
        XCTAssertEqual(grants.count, 1, "isolated authority retains only the required inference ceiling")
        XCTAssertEqual(grants.first?["name"] as? String, "burin-inference-boundary")
        owner.release(narrowed)
        owner.retire()
        _ = await narrowed.turn.bridge.waitForExit(timeout: 5)
    }

    /// A model or workspace change during a turn retires the warm runtime. The
    /// Mac app used to close the turn's own process there, so the turn died
    /// with a broken pipe and SIGTERM before it replied.
    @MainActor
    func testWorkspaceOwnerRetiresTheRuntimeOnlyAfterTheTurnHoldingItReleases() async throws {
        let fixture = try makeTurnFixture(warmHost: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let owner = HarnWorkspaceRuntime()
        defer { owner.retire() }
        let launcher = HarnRuntimeLauncher(kind: .burin, binaryPath: "/usr/bin/python3")
        let lease = try await owner.acquire(launcher: launcher, config: fixture.config,
                                            pipelinePath: fixture.pipeline.path, projectRoot: fixture.root.path, mode: nil)
        lease.turn.bridge.onRequest = { _ in
            await MainActor.run { owner.retire() }
            return .string("answered after a retire request")
        }
        let receipt = try await lease.turn.run(.init(pipelinePath: fixture.pipeline.path,
                                                     task: "retire mid-turn", projectRoot: fixture.root.path))
        XCTAssertTrue(receipt.completedNaturally)
        XCTAssertFalse(lease.turn.bridge.turnAdmission.isRetired)
        owner.release(lease)
        XCTAssertTrue(lease.turn.bridge.turnAdmission.isRetired)
        _ = await lease.turn.bridge.waitForExit(timeout: 5)
    }

    @MainActor
    func testMissingCloseReplyRetiresRuntimeAndNextTurnUsesReplacement() async throws {
        let fixture = try makeTurnFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let barrier = fixture.root.appendingPathComponent("ignore-close")
        try Data().write(to: barrier)
        var config = fixture.config
        config.extraEnvironment["BURIN_FAKE_HARN_CLOSE_BARRIER"] = barrier.path
        let owner = HarnWorkspaceRuntime()
        defer { owner.retire() }
        let launcher = HarnRuntimeLauncher(kind: .burin, binaryPath: "/usr/bin/python3")
        let first = try await owner.acquire(launcher: launcher, config: config,
                                            pipelinePath: fixture.pipeline.path, projectRoot: fixture.root.path, mode: nil)
        let started = Date()
        do {
            _ = try await first.turn.run(.init(pipelinePath: fixture.pipeline.path,
                                               task: "prompt-succeeds-close-hangs", projectRoot: fixture.root.path))
            XCTFail("a missing close response was accepted as a settled turn")
        } catch {
            XCTAssertLessThan(Date().timeIntervalSince(started), 15)
            XCTAssertFalse(first.turn.bridge.isRunning)
            XCTAssertNotNil(try readJSONRPCRequest(in: fixture.log, method: "session/prompt"))
            XCTAssertNotNil(try readJSONRPCRequest(in: fixture.log, method: "session/close"))
        }
        owner.release(first)
        try FileManager.default.removeItem(at: barrier)
        let next = try await owner.acquire(launcher: launcher, config: config,
                                           pipelinePath: fixture.pipeline.path, projectRoot: fixture.root.path, mode: nil)
        XCTAssertFalse(next.turn === first.turn)
        let receipt = try await next.turn.run(.init(pipelinePath: fixture.pipeline.path,
                                                    task: "replacement-works", projectRoot: fixture.root.path))
        XCTAssertTrue(receipt.completedNaturally)
        owner.release(next)
        owner.retire()
        _ = await next.turn.bridge.waitForExit(timeout: 5)
    }

    @MainActor
    func testNaturalPromptRunsSharedBoundaryAndClosesChildAfterHostCallback() async throws {
        let fixture = try makeTurnFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let turn = fixture.turn
        let dispatched = MutexBox(initialState: 0)
        var finished = 0
        var runningAtFinished = false
        var stopped = 0
        let receipt = try await turn.run(.init(
            pipelinePath: fixture.pipeline.path,
            task: "shared-boundary",
            projectRoot: fixture.root.path,
            onPromptDispatched: { dispatched.withLock { $0 += 1 } },
            onPromptFinished: {
                finished += 1
                runningAtFinished = turn.bridge.isRunning
            },
            onStoppedTurn: { stopped += 1 }
        ))
        XCTAssertEqual(dispatched.withLock { $0 }, 1)
        XCTAssertEqual(finished, 1)
        XCTAssertEqual(stopped, 0, "natural completion is not a user stop")
        XCTAssertTrue(runningAtFinished)
        XCTAssertTrue(receipt.completedNaturally)
        XCTAssertNil(receipt.hostResult)
        XCTAssertFalse(turn.bridge.isRunning)
        XCTAssertNotNil(try readJSONRPCRequest(in: fixture.log, method: "session/new"))
        XCTAssertNotNil(try readJSONRPCRequest(in: fixture.log, method: "session/prompt"))
    }

    @MainActor
    func testCapturedHostResultSurvivesItsCallbackStoppingThePrompt() async throws {
        let fixture = try makeTurnFixture(emitResult: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let captured = HarnAgentTurn.ResultSettlement()
        let callbacks = MutexBox(initialState: 0)
        fixture.turn.bridge.onRequest = { request in
            guard request.method == "builtin_call",
                  let args = request.params?.objectValue?["args"]?.arrayValue,
                  args.first?.stringValue == "runtime.set_result",
                  let text = args.last?.objectValue?["text"]?.stringValue else {
                throw HarnRuntimeError.assertionFailed("unexpected host request")
            }
            callbacks.withLock { $0 += 1 }
            captured.capture(.string(text))
            fixture.turn.cancel()
            return .bool(true)
        }
        do {
            let receipt = try await fixture.turn.run(.init(
                pipelinePath: fixture.pipeline.path,
                task: "capture-result", projectRoot: fixture.root.path,
                resultSettlement: captured
            ))
            XCTAssertFalse(receipt.completedNaturally)
            XCTAssertNil(receipt.terminal)
            XCTAssertEqual(receipt.hostResult?.asString, "captured-before-stop")
        } catch {
            XCTFail("captured host result was rethrown as a prompt failure: \(error)")
        }
        XCTAssertEqual(callbacks.withLock { $0 }, 1)
        XCTAssertEqual(captured.value?.asString, "captured-before-stop")
        XCTAssertFalse(fixture.turn.bridge.isRunning)
    }

    @MainActor
    func testCancellationAfterPromptDispatchSettlesHostAndChild() async throws {
        let fixture = try makeTurnFixture(blockPrompt: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let bridge = fixture.turn.bridge
        var finished = 0
        do {
            _ = try await fixture.turn.run(.init(
                pipelinePath: fixture.pipeline.path,
                task: "cancel-at-dispatch",
                projectRoot: fixture.root.path,
                resultSettlement: HarnAgentTurn.ResultSettlement(),
                onPromptDispatched: { bridge.cancel() },
                onPromptFinished: { finished += 1 }
            ))
            XCTFail("cancelled prompt returned a successful receipt")
        } catch {
            XCTAssertEqual(finished, 1)
            XCTAssertFalse(bridge.isRunning)
        }
    }

    @MainActor
    func testLaunchFailureFinishesHostWithoutWaitingForAnUnstartedProcess() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let turn = HarnAgentTurn(binaryPath: root.appendingPathComponent("absent-runtime").path, config: HarnVMConfig())
        let staleResult = HarnAgentTurn.ResultSettlement()
        staleResult.capture(.string("previous-attempt"))
        var finished = 0
        do {
            _ = try await turn.run(.init(
                pipelinePath: root.appendingPathComponent("absent.harn").path,
                task: "missing-runtime",
                projectRoot: root.path,
                resultSettlement: staleResult,
                onPromptFinished: { finished += 1 }
            ))
            XCTFail("missing runtime returned a receipt")
        } catch {
            XCTAssertEqual(finished, 1)
            XCTAssertFalse(turn.bridge.isRunning)
            XCTAssertNil(staleResult.value, "a previous result cannot turn a failed launch into success")
        }
    }

}

extension HarnAgentTurnTests {
    private struct TurnFixture: Sendable {
        let root: URL
        let pipeline: URL
        let log: URL
        let turn: HarnAgentTurn
        let config: HarnVMConfig
    }

    private func makeTurnFixture(blockPrompt: Bool = false, emitResult: Bool = false,
                                 keepsRuntimeAlive: Bool = false, cooperativeStop: Bool = false,
                                 ignoresTermination: Bool = false,
                                 warmHost: Bool = false, warmIngress: Bool = false,
                                 initializationDelay: TimeInterval = 0, timeoutSeconds: TimeInterval = 30,
                                 secondPromptDelay: TimeInterval = 0, reusesSession: Bool = false,
                                 turnLifetime: HarnVMConfig.TurnLifetime = .bounded,
                                 deadlineClock: HarnDeadlineClock? = nil) throws -> TurnFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("harn-turn-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = root.appendingPathComponent("fake-harn.py")
        let pipeline = root.appendingPathComponent("test.harn")
        let log = root.appendingPathComponent("stdin.jsonl")
        try fakeHarnScript().write(to: script, atomically: true, encoding: .utf8)
        try "pipeline test() {}\n".write(to: pipeline, atomically: true, encoding: .utf8)
        let config = HarnVMConfig(
            timeoutSeconds: timeoutSeconds,
            turnLifetime: turnLifetime,
            launchArgumentsPrefix: [script.path],
            extraEnvironment: [
                "BURIN_FAKE_HARN_LOG": log.path,
                "BURIN_FAKE_HARN_BLOCK_PROMPT": blockPrompt ? "1" : "0",
                "BURIN_FAKE_HARN_EMIT_RESULT": emitResult ? "1" : "0",
                "BURIN_FAKE_HARN_COOPERATIVE_STOP": cooperativeStop ? "1" : "0",
                "BURIN_FAKE_HARN_IGNORE_TERMINATION": ignoresTermination ? "1" : "0",
                "BURIN_FAKE_HARN_WARM_HOST": warmHost ? "1" : "0",
                "BURIN_FAKE_HARN_INITIALIZATION_DELAY": String(initializationDelay),
                "BURIN_FAKE_HARN_WARM_INGRESS": warmIngress ? "1" : "0",
                "BURIN_FAKE_HARN_SAME_SESSION": reusesSession ? "1" : "0",
                "BURIN_FAKE_HARN_SECOND_PROMPT_DELAY": String(secondPromptDelay)
            ]
        )
        let turn: HarnAgentTurn
        if let deadlineClock {
            turn = HarnAgentTurn(binaryPath: "/usr/bin/python3", config: config,
                                 keepsRuntimeAlive: keepsRuntimeAlive, deadlineClock: deadlineClock)
        } else {
            turn = HarnAgentTurn(binaryPath: "/usr/bin/python3", config: config, keepsRuntimeAlive: keepsRuntimeAlive)
        }
        return TurnFixture(root: root, pipeline: pipeline, log: log, turn: turn, config: config)
    }

    func testCleanTransportExitIsNotCompletionWithoutNaturalTerminal() {
        let missing = HarnAgentTurn.Receipt(terminal: nil, exitCode: 0)
        let workflow = HarnAgentTurn.Receipt(terminal: nil, exitCode: 0, promptStopReason: "end_turn")
        let stopped = HarnAgentTurn.Receipt(
            terminal: HarnAgentTerminalOutcome(
                kind: .policyBudget,
                reason: "max_iterations",
                owner: .unknown,
                terminalClass: nil
            ),
            exitCode: 0
        )
        let natural = HarnAgentTurn.Receipt(
            terminal: HarnAgentTerminalOutcome(
                kind: .natural,
                reason: "done",
                owner: .unknown,
                terminalClass: nil
            ),
            exitCode: 143
        )

        XCTAssertFalse(missing.completedNaturally)
        XCTAssertFalse(workflow.completedNaturally, "workflow success does not establish agent completion")
        XCTAssertFalse(stopped.completedNaturally)
        XCTAssertTrue(natural.completedNaturally)
    }
}
