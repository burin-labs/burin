//
//  ExternalHarnRuntimeTests.swift
//  BurinCoreTests
//
//  Stub-driven unit tests for the supervisor that owns the long-lived
//  `harn serve api` process. The real-binary integration test lives in
//  `LocalAgentServerClientReattachTests` so this suite stays fast
//  (sub-second, zero spawns).
//

import XCTest
@testable import BurinCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

final class ExternalHarnRuntimeTests: XCTestCase {

    private func makeTempRuntimeRoot() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-external-runtime-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makePlan(
        workspace: String = "/tmp/workspace-a",
        extraEnvironment: [String: String] = [:],
        apiKey: String? = nil,
        privacyProfile: PrivacyProfile = PrivacyProfile()
    ) -> ExternalHarnRuntime.LaunchPlan {
        ExternalHarnRuntime.LaunchPlan(
            workspaceRoot: workspace,
            pipelinePath: workspace + "/pipeline.harn",
            harnBinaryPath: "/usr/bin/true",
            bindHost: "127.0.0.1",
            extraEnvironment: extraEnvironment,
            apiKey: apiKey,
            privacyProfile: privacyProfile
        )
    }

    func testDeterministicPortIsStableForSameWorkspaceAndDiffersAcrossWorkspaces() {
        let portA = ExternalHarnRuntime.deterministicPort(for: "/Users/alice/projects/foo")
        let portB = ExternalHarnRuntime.deterministicPort(for: "/Users/alice/projects/foo")
        let portC = ExternalHarnRuntime.deterministicPort(for: "/Users/alice/projects/bar")
        XCTAssertEqual(portA, portB)
        XCTAssertNotEqual(portA, portC)
        XCTAssertTrue((28800..<29900).contains(portA))
    }

    func testLaunchEnvironmentUsesCanonicalRuntimePaths() {
        let env = ExternalHarnRuntime.harnLaunchEnvironment(
            for: makePlan(workspace: "/tmp/workspace-a")
        )
        XCTAssertEqual(env["HARN_PROJECT_ROOT"], "/tmp/workspace-a")
        XCTAssertEqual(env["HARN_STATE_DIR"], "/tmp/workspace-a/.harn")
        XCTAssertEqual(env["HARN_RUN_DIR"], "/tmp/workspace-a/.harn-runs")
        XCTAssertEqual(env["HARN_WORKTREE_DIR"], "/tmp/workspace-a/.harn/worktrees")
        XCTAssertEqual(env["BURIN_HARN_WORKSPACE_ANCHOR"], "/tmp/workspace-a")
        XCTAssertEqual(env["BURIN_HARN_RUNTIME_MODE"], "external_serve")
    }

    /// A run takes the project's choice as it is now. A server lives longer than that.
    func testPreparedAnswersTurnOffModelCallsForARunButNotForAServer() throws {
        let root = makeTempRuntimeRoot()
        let settings = root.appendingPathComponent(TestbenchRunSettings.file)
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = HarnVMBridge.modelCallsDisabledKey
        XCTAssertNil(HarnVMBridge.runtimeEnvironment(projectRoot: root.path)[key])

        try #"{"mode":"mock","mockFixturePath":""}"#.write(to: settings, atomically: true, encoding: .utf8)
        XCTAssertEqual(HarnVMBridge.runtimeEnvironment(projectRoot: root.path)[key], "1")
        XCTAssertNil(ExternalHarnRuntime.harnLaunchEnvironment(for: makePlan(workspace: root.path))[key])
        let chosen = makePlan(workspace: root.path, extraEnvironment: [key: "1"])
        XCTAssertEqual(ExternalHarnRuntime.harnLaunchEnvironment(for: chosen)[key], "1")
    }

    func testLaunchEnvironmentPreservesExplicitStateDirButOwnsProjectRoot() {
        let env = ExternalHarnRuntime.harnLaunchEnvironment(
            for: makePlan(
                workspace: "/tmp/workspace-a",
                extraEnvironment: [
                    "HARN_PROJECT_ROOT": "/tmp/override-root",
                    "HARN_STATE_DIR": "/tmp/override-state",
                    "EXTRA_FLAG": "1"
                ]
            )
        )
        XCTAssertEqual(env["HARN_PROJECT_ROOT"], "/tmp/workspace-a")
        XCTAssertEqual(env["HARN_STATE_DIR"], "/tmp/override-state")
        XCTAssertEqual(env["HARN_WORKTREE_DIR"], "/tmp/override-state/worktrees")
        XCTAssertEqual(env["EXTRA_FLAG"], "1")
    }

    func testServeAPIKeyUsesChildEnvironmentInsteadOfCommandArguments() {
        let plan = makePlan(apiKey: "external-serve-canary")
        let env = ExternalHarnRuntime.harnLaunchEnvironment(for: plan)
        XCTAssertEqual(env["HARN_SERVE_API_KEY"], "external-serve-canary")
        let arguments = ExternalHarnRuntime.detachedCommandArguments(for: plan, port: 8787)
        XCTAssertFalse(arguments.joined(separator: " ").contains("external-serve-canary"))
        XCTAssertFalse(arguments.contains("--api-key"))
    }

    func testEnsureRunningLaunchesAndPersistsStateOnFirstCall() async throws {
        let root = makeTempRuntimeRoot()
        let pidBox = MutexBox<Int32>(initialState: 0)
        let launches = MutexBox<Int>(initialState: 0)
        let runtime = ExternalHarnRuntime(
            runtimeRoot: root,
            launcher: { _, _, _ in
                launches.withLock { $0 += 1 }
                let pid: Int32 = 42_001
                pidBox.withLock { $0 = pid }
                return pid
            },
            livenessProbe: { _ in true },
            healthProbe: { _, _ in (ok: true, version: "0.8.42") }
        )
        let plan = makePlan()
        let handle = try await runtime.ensureRunning(plan: plan)
        XCTAssertEqual(launches.withLock { $0 }, 1)
        XCTAssertEqual(handle.state.pid, 42_001)
        XCTAssertEqual(handle.state.harnVersion, "0.8.42")
        XCTAssertNotNil(handle.state.baseURL)

        // State file written to the per-workspace directory.
        let stateURL = runtime.workspaceDirectory(for: plan.workspaceRoot)
            .appendingPathComponent("runtime.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stateURL.path))

        let reloaded = runtime.loadState(for: plan.workspaceRoot)
        XCTAssertEqual(reloaded?.pid, 42_001)
        XCTAssertEqual(reloaded?.harnVersion, "0.8.42")
    }

    func testHealthyWideServerRefusesNewCeilingAtEveryAdmissionWithoutStoppingIt() async throws {
        let root = makeTempRuntimeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let launches = MutexBox(initialState: 0)
        let probes = MutexBox(initialState: 0)
        let signals = MutexBox(initialState: 0)
        let runtime = ExternalHarnRuntime(
            runtimeRoot: root,
            launcher: { _, _, _ in launches.withLock { $0 += 1 }; return 4242 },
            livenessProbe: { _ in true },
            healthProbe: { _, _ in probes.withLock { $0 += 1 }; return (true, "test") },
            signaller: { _, _ in signals.withLock { $0 += 1 }; return 0 }
        )
        let wide = PrivacyProfile(inferenceReach: .anyHosted, allowTrainingDiscounts: true)
        let plan = makePlan(privacyProfile: wide)
        let handle = try await runtime.ensureRunning(plan: plan)
        XCTAssertEqual(handle.state.privacyProfile, wide)
        XCTAssertEqual(try runtime.loadState(for: plan.workspaceRoot, requiring: wide)?.pid, 4242)
        let attached = try await runtime.attachIfHealthy(workspaceRoot: plan.workspaceRoot, requiring: wide)
        XCTAssertEqual(attached?.state.pid, 4242)
        try await runtime.requireInferenceAdmission(
            workspaceRoot: plan.workspaceRoot, endpoint: try XCTUnwrap(handle.state.baseURL), privacyProfile: wide
        )
        let measuredProbes = probes.withLock { $0 }
        XCTAssertGreaterThan(measuredProbes, 0)
        let tight = PrivacyProfile(inferenceReach: .localOnly)
        XCTAssertThrowsError(try runtime.loadState(for: plan.workspaceRoot, requiring: tight))
        do {
            _ = try await runtime.ensureRunning(plan: makePlan(privacyProfile: tight))
            XCTFail("a healthy old server cannot silently keep the wider ceiling")
        } catch ExternalHarnRuntimeError.privacyCeilingMismatch {}
        do {
            _ = try await runtime.attachIfHealthy(workspaceRoot: plan.workspaceRoot, requiring: tight)
            XCTFail("rediscovery cannot attach the wider server")
        } catch ExternalHarnRuntimeError.privacyCeilingMismatch {}
        do {
            try await runtime.requireInferenceAdmission(
                workspaceRoot: plan.workspaceRoot, endpoint: try XCTUnwrap(handle.state.baseURL), privacyProfile: tight
            )
            XCTFail("a conversation cannot submit another prompt after tightening")
        } catch ExternalHarnRuntimeError.privacyCeilingMismatch {}
        XCTAssertEqual(probes.withLock { $0 }, measuredProbes, "mismatches refuse before network traffic")
        XCTAssertEqual(launches.withLock { $0 }, 1)
        XCTAssertEqual(signals.withLock { $0 }, 0)
        XCTAssertEqual(runtime.loadState(for: plan.workspaceRoot)?.privacyProfile, wide)
    }

    func testDamagedRecordCannotReadAsPermissionToLaunchOrAttach() async throws {
        let root = makeTempRuntimeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let launches = MutexBox(initialState: 0)
        let runtime = ExternalHarnRuntime(
            runtimeRoot: root,
            launcher: { _, _, _ in launches.withLock { $0 += 1 }; return 4242 },
            livenessProbe: { _ in true }, healthProbe: { _, _ in (true, "test") }
        )
        let plan = makePlan(privacyProfile: PrivacyProfile(inferenceReach: .localOnly))
        _ = try await runtime.ensureRunning(plan: plan)
        let stateURL = runtime.workspaceDirectory(for: plan.workspaceRoot).appendingPathComponent("runtime.json")
        try Data("{damaged".utf8).write(to: stateURL)
        XCTAssertGreaterThan(try Data(contentsOf: stateURL).count, 0)
        XCTAssertThrowsError(try runtime.loadState(for: plan.workspaceRoot, requiring: PrivacyProfile(inferenceReach: .localOnly)))
        do {
            _ = try await runtime.ensureRunning(plan: plan)
            XCTFail("an unreadable record must not authorize replacement")
        } catch ExternalHarnRuntimeError.stateCorrupt(_) {}
        do {
            _ = try await runtime.attachIfHealthy(workspaceRoot: plan.workspaceRoot, requiring: PrivacyProfile(inferenceReach: .localOnly))
            XCTFail("an unreadable record must not authorize attachment")
        } catch ExternalHarnRuntimeError.stateCorrupt(_) {}
        XCTAssertEqual(launches.withLock { $0 }, 1)
        do {
            try await runtime.shutdown(workspaceRoot: plan.workspaceRoot)
            XCTFail("an unreadable record must not report a successful stop")
        } catch ExternalHarnRuntimeError.stateCorrupt(_) {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: stateURL.path))
    }

    func testTypedLaunchCeilingOverridesExtraEnvironmentAndDefaultsToLocalOnly() {
        let key = PrivacyProfile.hostBoundaryEnvironmentKey
        XCTAssertEqual(ExternalHarnRuntime.harnLaunchEnvironment(for: makePlan())[key], PrivacyProfile().hostBoundaryJSON)
        let tight = PrivacyProfile(inferenceReach: .localOnly)
        let environment = ExternalHarnRuntime.harnLaunchEnvironment(for: makePlan(
            extraEnvironment: [key: "untrusted-wide-value", "UNRELATED": "retained"], privacyProfile: tight
        ))
        XCTAssertEqual(environment[key], tight.hostBoundaryJSON)
        XCTAssertEqual(environment["UNRELATED"], "retained")
    }

    func testEnsureRunningReusesHealthyRecord() async throws {
        let root = makeTempRuntimeRoot()
        let launches = MutexBox<Int>(initialState: 0)
        let runtime = ExternalHarnRuntime(
            runtimeRoot: root,
            launcher: { _, _, _ in
                launches.withLock { $0 += 1 }
                return 4_242
            },
            livenessProbe: { _ in true },
            healthProbe: { _, _ in (ok: true, version: "0.8.42") }
        )
        let plan = makePlan(workspace: "/tmp/workspace-reuse")

        _ = try await runtime.ensureRunning(plan: plan)
        _ = try await runtime.ensureRunning(plan: plan)
        _ = try await runtime.ensureRunning(plan: plan)

        XCTAssertEqual(
            launches.withLock { $0 },
            1,
            "subsequent ensureRunning calls must reuse the existing healthy process"
        )
    }

    /// Two runtimes in one process (the IDE has several) asking at once for
    /// the same workspace: before, both launched and their publishes shared
    /// one temporary file, so one failed with "runtime.json.tmp couldn't be
    /// moved" (main CI 39308185052).
    func testConcurrentEnsureRunningLaunchesOnceAndNeverFailsToPublish() async throws {
        let root = makeTempRuntimeRoot()
        let launches = MutexBox<Int>(initialState: 0)
        let runtimes = (0..<2).map { _ in
            ExternalHarnRuntime(
                runtimeRoot: root,
                launcher: { _, _, _ in launches.withLock { $0 += 1 }; return 4_243 },
                livenessProbe: { _ in true },
                healthProbe: { _, _ in (ok: true, version: "0.8.42") }
            )
        }
        let plan = makePlan(workspace: "/tmp/workspace-concurrent")
        try await withThrowingTaskGroup(of: Int32.self) { group in
            for index in 0..<16 {
                let runtime = runtimes[index % 2]
                group.addTask { try await runtime.ensureRunning(plan: plan).state.pid }
            }
            for try await pid in group { XCTAssertEqual(pid, 4_243) }
        }
        XCTAssertEqual(launches.withLock { $0 }, 1, "concurrent callers must share one server")
    }

    /// A shutdown racing launches for the same workspace used to delete the
    /// directory a launch was publishing into. Every call must still finish.
    func testShutdownRacingLaunchesNeverBreaksAPublish() async throws {
        let root = makeTempRuntimeRoot()
        let runtime = ExternalHarnRuntime(
            runtimeRoot: root,
            launcher: { _, _, _ in 4_244 },
            livenessProbe: { _ in false },
            healthProbe: { _, _ in (ok: true, version: "0.8.42") }
        )
        let plan = makePlan(workspace: "/tmp/workspace-shutdown-race")
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<24 {
                if index.isMultiple(of: 3) {
                    group.addTask { try await runtime.shutdown(workspaceRoot: plan.workspaceRoot, gracePeriod: 0) }
                } else {
                    group.addTask { _ = try await runtime.ensureRunning(plan: plan) }
                }
            }
            try await group.waitForAll()
        }
    }

    func testEnsureRunningRelaunchesWhenRecordedPIDIsDead() async throws {
        let root = makeTempRuntimeRoot()
        let plan = makePlan(workspace: "/tmp/workspace-stale-pid")

        // Round 1: launch.
        let launches = MutexBox<Int>(initialState: 0)
        let firstRuntime = ExternalHarnRuntime(
            runtimeRoot: root,
            launcher: { _, _, _ in
                launches.withLock { $0 += 1 }
                return Int32(1_000 + launches.withLock { $0 })
            },
            livenessProbe: { _ in true },
            healthProbe: { _, _ in (ok: true, version: "0.8.42") }
        )
        _ = try await firstRuntime.ensureRunning(plan: plan)
        XCTAssertEqual(launches.withLock { $0 }, 1)

        // Round 2: PID has died — must relaunch and rewrite runtime.json.
        let secondRuntime = ExternalHarnRuntime(
            runtimeRoot: root,
            launcher: { _, _, _ in
                launches.withLock { $0 += 1 }
                return Int32(1_000 + launches.withLock { $0 })
            },
            livenessProbe: { _ in false },
            healthProbe: { _, _ in (ok: true, version: "0.8.42") }
        )
        let handle = try await secondRuntime.ensureRunning(plan: plan)
        XCTAssertEqual(launches.withLock { $0 }, 2)
        XCTAssertNotEqual(handle.state.pid, 1_001)
    }

    func testEnsureRunningRelaunchesWhenHealthProbeFails() async throws {
        let root = makeTempRuntimeRoot()
        let plan = makePlan(workspace: "/tmp/workspace-unhealthy")
        let healthResponses = MutexBox<[Bool]>(initialState: [false, true])  // first call dead, second alive
        let launches = MutexBox<Int>(initialState: 0)
        let signals = MutexBox<[[Int32]]>(initialState: [])
        let runtime = ExternalHarnRuntime(
            runtimeRoot: root,
            launcher: { _, _, _ in
                launches.withLock { $0 += 1 }
                return 9_999
            },
            livenessProbe: { _ in true },
            healthProbe: { _, _ in
                let ok = healthResponses.withLock { state -> Bool in
                    if state.isEmpty { return true }
                    return state.removeFirst()
                }
                return (ok: ok, version: "0.8.42")
            },
            signaller: { pid, signal in
                signals.withLock { $0.append([pid, signal]) }
                return 0
            }
        )

        // First ensureRunning: no prior state, so launches once and the
        // launch's waitForReady consumes the `true` from the health queue.
        _ = try await runtime.ensureRunning(plan: plan)
        XCTAssertEqual(launches.withLock { $0 }, 1)

        // Refill so the next call sees an unhealthy reuse probe followed
        // by a healthy waitForReady after relaunch.
        healthResponses.withLock { $0 = [false, true] }
        _ = try await runtime.ensureRunning(plan: plan)
        XCTAssertEqual(launches.withLock { $0 }, 2)
        // The unhealthy record is reaped through the injected signaller, so
        // the made-up pid never reaches a real kill().
        XCTAssertEqual(signals.withLock { $0 }, [[9_999, SIGTERM]])
    }

    func testFakedLivenessNeverSignalsARealProcess() async throws {
        // A child this test owns, so a real SIGTERM would be observable.
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        let pid = child.processIdentifier

        let root = makeTempRuntimeRoot()
        let plan = makePlan(workspace: "/tmp/workspace-faked-liveness")
        let runtime = ExternalHarnRuntime(
            runtimeRoot: root,
            launcher: { _, _, _ in pid },
            livenessProbe: { _ in true },
            healthProbe: { _, _ in (ok: true, version: "0.8.42") }
        )
        _ = try await runtime.ensureRunning(plan: plan)
        try await runtime.shutdown(workspaceRoot: plan.workspaceRoot, gracePeriod: 0.2)

        XCTAssertTrue(child.isRunning, "a pid vouched for only by a faked probe must not be signalled")
    }

    func testAttachIfHealthyReturnsNilWhenStateAbsent() async throws {
        let runtime = ExternalHarnRuntime(runtimeRoot: makeTempRuntimeRoot())
        let result = try await runtime.attachIfHealthy(workspaceRoot: "/never/launched")
        XCTAssertNil(result)
    }

    func testAttachIfHealthyReturnsHandleWhenLiveAndHealthy() async throws {
        let root = makeTempRuntimeRoot()
        let plan = makePlan(workspace: "/tmp/workspace-attach")
        let launchRuntime = ExternalHarnRuntime(
            runtimeRoot: root,
            launcher: { _, _, _ in 12_345 },
            livenessProbe: { _ in true },
            healthProbe: { _, _ in (ok: true, version: "0.8.42") }
        )
        _ = try await launchRuntime.ensureRunning(plan: plan)

        // A fresh runtime instance (simulating an IDE re-launch with no
        // in-memory state) should rediscover via the on-disk record.
        let attachRuntime = ExternalHarnRuntime(
            runtimeRoot: root,
            livenessProbe: { _ in true },
            healthProbe: { _, _ in (ok: true, version: "0.8.42") }
        )
        let handle = try await attachRuntime.attachIfHealthy(workspaceRoot: plan.workspaceRoot)
        XCTAssertEqual(handle?.state.pid, 12_345)
        XCTAssertEqual(handle?.state.workspaceRoot, plan.workspaceRoot)
    }

    func testIsPortAvailableTrueForUnboundPortFalseAfterBind() throws {
        // Round-trip: bind a kernel-allocated socket on 127.0.0.1, ask
        // the runtime whether the same port is available, expect false.
        #if canImport(Darwin)
        let sockType = SOCK_STREAM
        #elseif canImport(Glibc)
        let sockType = Int32(SOCK_STREAM.rawValue)
        #else
        throw XCTSkip("no socket support")
        #endif
        let bound = socket(AF_INET, sockType, 0)
        XCTAssertGreaterThan(bound, -1)
        defer { close(bound) }
        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0  // let the kernel pick
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var addrCopy = addr
        let bindResult = withUnsafePointer(to: &addrCopy) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                #if canImport(Darwin)
                return Darwin.bind(bound, sock, socklen_t(MemoryLayout<sockaddr_in>.size))
                #elseif canImport(Glibc)
                return Glibc.bind(bound, sock, socklen_t(MemoryLayout<sockaddr_in>.size))
                #else
                return -1
                #endif
            }
        }
        XCTAssertEqual(bindResult, 0)

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                getsockname(bound, sock, &len)
            }
        }
        XCTAssertEqual(nameResult, 0)
        let port = Int(UInt16(bigEndian: boundAddr.sin_port))
        XCTAssertGreaterThan(port, 0)

        XCTAssertFalse(
            ExternalHarnRuntime.isPortAvailable(host: "127.0.0.1", port: port),
            "isPortAvailable should report `false` for a currently-bound port"
        )

        // A high port we are deliberately not binding should be available
        // assuming nothing else on the test machine grabbed it.
        XCTAssertTrue(ExternalHarnRuntime.isPortAvailable(host: "127.0.0.1", port: 65_321))
    }

    func testRehydrateCacheRendersLiveCountBeforeServerAttach() async throws {
        let snapshotURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-rehydrate-\(UUID().uuidString).json")
        let persistent = PersistentSessionRegistry(storeURL: snapshotURL)
        let record = PersistentSessionRecord(
            id: UUID().uuidString,
            kind: "agentLoop",
            label: "scope long-runner",
            projectRoot: "/repo",
            task: "build feature",
            startedAt: Date(),
            state: "running",
            externalSessionID: "sess-12345",
            externalRuntimeBaseURL: "http://127.0.0.1:28900"
        )
        try persistent.saveSync([record])

        let snapshot = persistent.load()
        XCTAssertEqual(snapshot.liveCount, 1)
        XCTAssertEqual(snapshot.records.first?.externalSessionID, "sess-12345")
    }
}

// Launch ownership: no launched server may run unrecorded (#11579).
extension ExternalHarnRuntimeTests {
    func testCancelledCallerDoesNotLaunchAnotherServer() async throws {
        let root = makeTempRuntimeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let launches = MutexBox(initialState: 0)
        let readinessStarted = AsyncStream<Void>.makeStream()
        let releaseReadiness = AsyncStream<Void>.makeStream()
        let firstRuntime = ExternalHarnRuntime(
            runtimeRoot: root,
            launcher: { _, _, _ in launches.withLock { $0 += 1 }; return 4_250 },
            livenessProbe: { _ in true },
            healthProbe: { _, _ in
                readinessStarted.continuation.yield(Void())
                for await _ in releaseReadiness.stream { break }
                return (true, "test")
            }
        )
        let replacingRuntime = ExternalHarnRuntime(
            runtimeRoot: root,
            launcher: { _, _, _ in launches.withLock { $0 += 1 }; return 4_251 },
            livenessProbe: { _ in false },
            healthProbe: { _, _ in (true, "test") }
        )
        let plan = makePlan(workspace: "/tmp/workspace-cancelled-queued-launch")
        let first = Task {
            defer { readinessStarted.continuation.finish() }
            return try await firstRuntime.ensureRunning(plan: plan)
        }
        for await _ in readinessStarted.stream { break }
        let cancelled = Task { try await replacingRuntime.ensureRunning(plan: plan) }
        cancelled.cancel()
        releaseReadiness.continuation.yield(Void())
        _ = try await first.value
        do {
            _ = try await cancelled.value
            XCTFail("the cancelled caller was allowed to enter the launch body")
        } catch is CancellationError {}
        XCTAssertEqual(launches.withLock { $0 }, 1, "the cancelled caller launched a replacement server")
        XCTAssertEqual(firstRuntime.loadState(for: plan.workspaceRoot)?.pid, 4_250)

        let next = try await replacingRuntime.ensureRunning(plan: plan)
        XCTAssertEqual(next.state.pid, 4_251, "cancellation must leave the gate usable by the next caller")
        XCTAssertEqual(launches.withLock { $0 }, 2)
    }

    func testCancelledAdmittedLaunchDoesNotEnterItsBody() async throws {
        let gate = WorkspaceLaunchGate()
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let bodies = MutexBox(initialState: 0)
        let first = try await gate.enqueue("workspace") {
            entered.continuation.yield(Void())
            for await _ in release.stream { break }
        }
        for await _ in entered.stream { break }
        let cancelled = try await gate.enqueue("workspace") { bodies.withLock { $0 += 1 } }
        cancelled.cancel()
        release.continuation.yield(Void())
        try await first.value
        do {
            try await cancelled.value
            XCTFail("the cancelled task entered its body after its predecessor finished")
        } catch is CancellationError {}
        XCTAssertEqual(bodies.withLock { $0 }, 0)

        try await gate.serialize("workspace") { bodies.withLock { $0 += 1 } }
        XCTAssertEqual(bodies.withLock { $0 }, 1, "the next caller must still be able to enter")
    }

    /// A launcher that throws on the first call must not stop the next
    /// caller: it launches the one server and gets a handle.
    func testThrowingFirstLauncherLeavesTheNextCallerOneServer() async throws {
        let root = makeTempRuntimeRoot()
        let attempts = MutexBox<Int>(initialState: 0)
        let launched = MutexBox<Int>(initialState: 0)
        let runtime = ExternalHarnRuntime(
            runtimeRoot: root,
            launcher: { _, _, _ in
                let attempt = attempts.withLock { $0 += 1; return $0 }
                if attempt == 1 { throw ExternalHarnRuntimeError.launchFailed("first launch fails") }
                launched.withLock { $0 += 1 }
                return 4_245
            },
            livenessProbe: { _ in true },
            healthProbe: { _, _ in (ok: true, version: "0.8.42") }
        )
        let plan = makePlan(workspace: "/tmp/workspace-throwing-launcher")
        let results = await withTaskGroup(of: Bool.self) { group -> [Bool] in
            for _ in 0..<2 {
                group.addTask { (try? await runtime.ensureRunning(plan: plan)) != nil }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        XCTAssertEqual(results.filter { $0 }.count, 1, "one caller saw the failed launch, the other got the server")
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(launched.withLock { $0 }, 1)
    }

    /// A server that never becomes ready is stopped, never left running with
    /// no record.
    func testReadinessFailureStopsTheLaunchedServer() async throws {
        let root = makeTempRuntimeRoot()
        let signals = MutexBox<[Int32]>(initialState: [])
        let runtime = ExternalHarnRuntime(
            runtimeRoot: root,
            launcher: { _, _, _ in 4_246 },
            livenessProbe: { _ in true },
            healthProbe: { _, _ in (ok: false, version: nil) },
            signaller: { pid, signal in
                if pid == 4_246 { signals.withLock { $0.append(signal) } }
                return 0
            },
            readinessTimeout: 0.3
        )
        let plan = makePlan(workspace: "/tmp/workspace-never-ready")
        do {
            _ = try await runtime.ensureRunning(plan: plan)
            XCTFail("a server that never became ready was accepted")
        } catch {}
        XCTAssertEqual(signals.withLock { $0 }.first, SIGTERM, "the launched server was left running")
        XCTAssertNil(runtime.loadState(for: plan.workspaceRoot), "a server that never became ready was recorded")
    }

    /// Shutdown clears the workspace's runtime files but keeps the lock file
    /// itself: a waiter on a deleted lock file and a newcomer on a fresh one
    /// would otherwise both hold "the" lock and both launch.
    func testShutdownKeepsTheLaunchLockFile() async throws {
        let root = makeTempRuntimeRoot()
        let runtime = ExternalHarnRuntime(
            runtimeRoot: root,
            launcher: { _, _, _ in 4_248 },
            livenessProbe: { _ in false },
            healthProbe: { _, _ in (ok: true, version: "0.8.42") }
        )
        let plan = makePlan(workspace: "/tmp/workspace-lock-survives")
        _ = try await runtime.ensureRunning(plan: plan)
        let directory = runtime.workspaceDirectory(for: plan.workspaceRoot)
        let lockPath = directory.appendingPathComponent("launch.lock").path
        let before = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: lockPath)[.systemFileNumber] as? Int)
        try await runtime.shutdown(workspaceRoot: plan.workspaceRoot, gracePeriod: 0)
        XCTAssertNil(runtime.loadState(for: plan.workspaceRoot), "shutdown left the runtime record")
        let after = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: lockPath)[.systemFileNumber] as? Int)
        XCTAssertEqual(before, after, "shutdown replaced the lock file, so two lockers could each hold one")
    }

    /// A shutdown that cannot take the launch lock refuses and touches nothing:
    /// the recorded server may be one another IDE process is reusing.
    func testShutdownWithoutTheLaunchLockRefusesAndKillsNothing() async throws {
        let root = makeTempRuntimeRoot()
        let signals = MutexBox<[Int32]>(initialState: [])
        let runtime = ExternalHarnRuntime(
            runtimeRoot: root,
            launcher: { _, _, _ in 4_249 },
            livenessProbe: { _ in true },
            healthProbe: { _, _ in (ok: true, version: "0.8.42") },
            signaller: { _, signal in signals.withLock { $0.append(signal) }; return 0 },
            launchLockTimeout: 0.3
        )
        let plan = makePlan(workspace: "/tmp/workspace-shutdown-lock-held")
        _ = try await runtime.ensureRunning(plan: plan)
        let lockPath = runtime.workspaceDirectory(for: plan.workspaceRoot).appendingPathComponent("launch.lock").path
        let fd = open(lockPath, O_RDWR | O_CREAT, 0o600)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        do {
            try await runtime.shutdown(workspaceRoot: plan.workspaceRoot, gracePeriod: 0)
            XCTFail("shutdown went ahead without the launch lock")
        } catch {}
        XCTAssertEqual(signals.withLock { $0 }, [], "shutdown signalled a server it did not hold the lock for")
        XCTAssertNotNil(runtime.loadState(for: plan.workspaceRoot), "shutdown removed the record without the lock")
    }

    /// Another IDE process holding the launch lock makes this caller wait,
    /// then reuse the server that process recorded instead of launching one.
    func testHeldLaunchLockMakesTheCallerWaitAndReuse() async throws {
        let root = makeTempRuntimeRoot()
        let launches = MutexBox<Int>(initialState: 0)
        let make = {
            ExternalHarnRuntime(
                runtimeRoot: root,
                launcher: { _, _, _ in launches.withLock { $0 += 1 }; return 4_247 },
                livenessProbe: { _ in true },
                healthProbe: { _, _ in (ok: true, version: "0.8.42") }
            )
        }
        let plan = makePlan(workspace: "/tmp/workspace-held-lock")
        _ = try await make().ensureRunning(plan: plan)
        let lockPath = make().workspaceDirectory(for: plan.workspaceRoot).appendingPathComponent("launch.lock").path
        let fd = open(lockPath, O_RDWR | O_CREAT, 0o600)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        let finished = MutexBox<Bool>(initialState: false)
        let waiting = Task {
            _ = try await make().ensureRunning(plan: plan)
            finished.withLock { $0 = true }
        }
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertFalse(finished.withLock { $0 }, "a caller launched while another process held the lock")
        close(fd)
        try await waiting.value
        XCTAssertTrue(finished.withLock { $0 })
        XCTAssertEqual(launches.withLock { $0 }, 1, "the waiting caller reused the recorded server")
    }
}
