//
//  LocalAgentServerClientReattachTests.swift
//  BurinCoreTests
//
//  Spec verification test:
//
//      func test_session_survives_client_disconnect() async throws {
//        let server = try await TestHarnServer.startEphemeral()
//        let client = LocalAgentServerClient(endpoint: server.endpoint)
//        let sessionID = try await client.openSession()
//        try await client.startTask("...")
//        await client.disconnect()
//        let client2 = LocalAgentServerClient(endpoint: server.endpoint)
//        try await client2.attach(sessionID: sessionID)
//        let sessions = try await client2.listSessions()
//        XCTAssert(sessions.contains(where: { $0.id == sessionID }))
//        let events = try await client2.replay(sessionID: sessionID, since: .now.advanced(by: -10))
//        XCTAssertGreaterThan(events.count, 0)
//      }
//
//  Plus the supervisor-aware reattach path: launching a long-lived
//  external `harn serve api`, persisting state, simulating an IDE
//  re-launch by tearing down all client-side state, and verifying that
//  `ExternalHarnRuntime.attachIfHealthy` rediscovers the server.
//

import AcceptanceSupport
import XCTest
@testable import BurinCore

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

final class LocalAgentServerClientReattachTests: XCTestCase {

    // Spawns a live `harn serve api` child over a socket; gated to the
    // non-required integration lane so an environmental subprocess crash can't
    // SIGBUS the whole required `swift test` run. See
    // SubprocessIntegrationTestSupport.
    override func setUpWithError() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
    }

    func testSessionSurvivesClientDisconnect() async throws {
        try await withTestHarnServer { server in
            let client = LocalAgentServerClient(endpoint: server.endpoint)

            let sessionID = try await client.createSession()
            XCTAssertFalse(sessionID.isEmpty)
            _ = try await client.startTask(sessionID: sessionID, prompt: "hello")

            // Simulate IDE quit.
            await client.disconnect()

            // Simulate quit-and-relaunch by constructing a brand-new
            // client against the still-running server.
            let client2 = LocalAgentServerClient(endpoint: server.endpoint)
            let attached = try await client2.attach(sessionID: sessionID)
            XCTAssertEqual(attached.id, sessionID)

            let sessions = try await client2.listSessions()
            XCTAssertTrue(
                sessions.contains(where: { $0.id == sessionID }),
                "reattached client must see the previously-opened session"
            )

            let events = try await client2.replay(
                sessionID: sessionID,
                since: Date().addingTimeInterval(-60)
            )
            XCTAssertGreaterThan(
                events.count, 0,
                "the session.created event should at minimum be replayable"
            )
        }
    }

    func testExternalRuntimeRediscoversServerAfterClientStateLoss() async throws {
        try await withTestHarnServer { server in
            let runtimeRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("burin-runtime-reattach-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: runtimeRoot, withIntermediateDirectories: true)

            // Round 1: an out-of-band supervisor (here: our test fixture)
            // already launched the server. `adopt(state:)` registers it
            // in the per-workspace runtime cache without trying to spawn
            // anything new.
            let publishRuntime = ExternalHarnRuntime(runtimeRoot: runtimeRoot)
            try publishRuntime.adopt(state: ExternalHarnRuntimeState(
                workspaceRoot: server.workspaceRoot,
                pipelinePath: server.pipelinePath,
                harnBinaryPath: server.binaryPath,
                harnVersion: "test-fixture",
                pid: server.pid,
                bindHost: "127.0.0.1",
                port: server.port,
                apiKey: nil,
                startedAt: Date(),
                logPath: ""
            ))

            // Round 2: brand-new ExternalHarnRuntime (no in-memory state)
            // should rediscover via the on-disk runtime.json + a real
            // /health probe against the still-running server.
            let attachRuntime = ExternalHarnRuntime(runtimeRoot: runtimeRoot)
            let rediscovered = try await attachRuntime.attachIfHealthy(workspaceRoot: server.workspaceRoot)
            XCTAssertNotNil(rediscovered)
            XCTAssertEqual(rediscovered?.state.port, server.port)
            XCTAssertEqual(rediscovered?.state.pid, server.pid)
        }
    }

    func testAuthenticatedDualClientMobileRemoteControlProof() async throws {
        let apiKey = "burin-mobile-proof-token"
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Tests/Fixtures/mobile-remote-proof-agent.harn")

        try await withTestHarnServer(apiKey: apiKey, pipelineURL: fixture, retainFailureLog: true) { server in
            try await Self.assertAuthenticationRequired(server: server)
            let clients = try await Self.attachProofClients(
                server: server,
                apiKey: apiKey
            )
            let initial = try await Self.proveFanoutAndActiveControls(clients)
            let reconnect = try await Self.proveCursorReconnect(clients, after: initial)
            try Self.emitMobileRemoteReceipt(initial: initial, reconnect: reconnect)
        }
    }

    private struct ProofClients {
        let desktop: LocalAgentServerClient
        let mobile: LocalAgentServerClient
        let sessionID: String
    }

    private struct InitialProof {
        let firstTaskID: String
        let resumeCursor: String
        let desktopLatencyMS: Double
        let mobileLatencyMS: Double
        let takeoverLatencyMS: Double
        let steeringLatencyMS: Double
        let cancelLatencyMS: Double
    }

    private struct ReconnectProof {
        let latencyMS: Double
        let eventCount: Int
        let duplicateCount: Int
    }

    private static func proveFanoutAndActiveControls(_ clients: ProofClients) async throws -> InitialProof {
        let baseline = try await clients.desktop.listSessionEvents(sessionID: clients.sessionID)
        let desktopFeed = NotificationRecorder()
        let mobileFeed = NotificationRecorder()
        let desktopBridge = HarnAgentsTaskStreamBridge(
            configuration: clients.desktop.sessionEventStreamConfiguration(
                sessionID: clients.sessionID,
                afterEventID: baseline.last?.id
            ),
            onNotification: { await desktopFeed.record($0) }
        )
        let mobileBridge = HarnAgentsTaskStreamBridge(
            configuration: clients.mobile.sessionEventStreamConfiguration(
                sessionID: clients.sessionID,
                afterEventID: baseline.last?.id
            ),
            onNotification: { await mobileFeed.record($0) }
        )
        desktopBridge.start()
        mobileBridge.start()
        defer {
            desktopBridge.cancel()
            mobileBridge.cancel()
        }
        try await Task.sleep(nanoseconds: 500_000_000)

        let submittedAt = Date()
        let task = try await startWorkingTask(
            client: clients.mobile,
            sessionID: clients.sessionID,
            prompt: "Start the mobile remote-control proof."
        )
        let takeoverStartedAt = Date()
        let takeover = try await clients.mobile.attachLiveClient(
            sessionID: clients.sessionID,
            clientID: "mobile-proof",
            mode: .controller,
            takeover: true,
            metadata: ["surface": .string("mobile-web")]
        )
        XCTAssertEqual(takeover.previousControllerID, "desktop-proof")
        XCTAssertEqual(takeover.activeControllerID, "mobile-proof")
        XCTAssertEqual(takeover.client?.promptInjection, true)
        XCTAssertEqual(takeover.client?.permissionRouting, true)
        let takeoverLatency = Date().timeIntervalSince(takeoverStartedAt) * 1_000

        let steeringStartedAt = Date()
        let messageID = try await clients.mobile.sendTaskMessage(
            taskID: task.id,
            kind: .input,
            text: "Steer through the canonical task message path.",
            metadata: ["source": .string("mobile-web")]
        )
        XCTAssertFalse(messageID.isEmpty)
        let steeringLatency = Date().timeIntervalSince(steeringStartedAt) * 1_000
        let cancelStartedAt = Date()
        try await clients.mobile.cancelTask(taskID: task.id, reason: "proof explicit cancel")
        let cancelledTask = try await waitForTask(client: clients.mobile, taskID: task.id) {
            $0.isTerminal
        }
        try await assertCancelledTaskRejectsSteering(client: clients.mobile, taskID: task.id, status: cancelledTask.status)

        async let desktopNotice = firstSessionNotification(from: desktopFeed, sessionID: clients.sessionID)
        async let mobileNotice = firstSessionNotification(from: mobileFeed, sessionID: clients.sessionID)
        let (desktopObserved, desktopAt) = try await desktopNotice
        let (mobileObserved, mobileAt) = try await mobileNotice
        let desktopLatency = desktopAt.timeIntervalSince(submittedAt) * 1_000
        let mobileLatency = mobileAt.timeIntervalSince(submittedAt) * 1_000
        XCTAssertLessThan(desktopLatency, 5_000)
        XCTAssertLessThan(mobileLatency, 5_000)
        XCTAssertEqual(eventID(from: desktopObserved), eventID(from: mobileObserved))
        let settled = try await waitForSessionEventsToSettle(
            client: clients.desktop,
            sessionID: clients.sessionID
        )
        return InitialProof(
            firstTaskID: task.id,
            resumeCursor: try XCTUnwrap(settled.last?.id),
            desktopLatencyMS: desktopLatency,
            mobileLatencyMS: mobileLatency,
            takeoverLatencyMS: takeoverLatency,
            steeringLatencyMS: steeringLatency,
            cancelLatencyMS: Date().timeIntervalSince(cancelStartedAt) * 1_000
        )
    }

    private static func proveCursorReconnect(
        _ clients: ProofClients,
        after initial: InitialProof
    ) async throws -> ReconnectProof {
        let feed = NotificationRecorder()
        let bridge = HarnAgentsTaskStreamBridge(
            configuration: clients.mobile.sessionEventStreamConfiguration(
                sessionID: clients.sessionID,
                afterEventID: initial.resumeCursor
            ),
            onNotification: { await feed.record($0) }
        )
        bridge.start()
        defer { bridge.cancel() }
        try await Task.sleep(nanoseconds: 500_000_000)
        let continuedAt = Date()
        let task = try await startWorkingTask(
            client: clients.mobile,
            sessionID: clients.sessionID,
            prompt: "Continue the same Harn session after mobile reconnect."
        )
        try await clients.mobile.cancelTask(taskID: task.id, reason: "proof cleanup")
        let (_, observedAt) = try await firstSessionNotification(from: feed, sessionID: clients.sessionID)
        let latency = observedAt.timeIntervalSince(continuedAt) * 1_000
        XCTAssertLessThan(latency, 5_000)
        XCTAssertNotEqual(task.id, initial.firstTaskID)
        _ = try await waitForTask(client: clients.mobile, taskID: task.id) {
            $0.isTerminal
        }
        let events = try await waitForSessionEvents(
            client: clients.mobile,
            sessionID: clients.sessionID,
            afterEventID: initial.resumeCursor
        )
        XCTAssertFalse(events.isEmpty)
        XCTAssertFalse(events.contains(where: { $0.id == initial.resumeCursor }))
        let uniqueCount = Set(events.map(\.id)).count
        XCTAssertEqual(uniqueCount, events.count)
        return ReconnectProof(
            latencyMS: latency,
            eventCount: events.count,
            duplicateCount: events.count - uniqueCount
        )
    }

    private static func assertAuthenticationRequired(server: TestHarnServer) async throws {
        let unauthorized = LocalAgentServerClient(
            endpoint: server.endpoint, httpClient: MobileRemoteProofHTTPClient(client: .unauthenticated)
        )
        do {
            _ = try await unauthorized.listSessions()
            XCTFail("token-protected Harn server accepted an unauthenticated session read")
        } catch let error as LocalAgentServerError {
            guard case .requestFailed(let statusCode, _) = error else {
                return XCTFail("expected an HTTP auth failure, got \(error)")
            }
            XCTAssertEqual(statusCode, 401)
        }
    }

    private static func attachProofClients(
        server: TestHarnServer,
        apiKey: String
    ) async throws -> ProofClients {
        let desktop = LocalAgentServerClient(
            endpoint: server.endpoint, apiKey: apiKey, httpClient: MobileRemoteProofHTTPClient(client: .desktop)
        )
        let mobile = LocalAgentServerClient(
            endpoint: server.endpoint, apiKey: apiKey, httpClient: MobileRemoteProofHTTPClient(client: .mobile)
        )
        let sessionID = try await desktop.createSession(metadata: [
            "proof": .string("burin-code-4567")
        ])
        let desktopState = try await desktop.attachLiveClient(
            sessionID: sessionID,
            clientID: "desktop-proof",
            mode: .controller,
            metadata: ["surface": .string("desktop")]
        )
        XCTAssertEqual(desktopState.activeControllerID, "desktop-proof")
        let mobileState = try await mobile.attachLiveClient(
            sessionID: sessionID,
            clientID: "mobile-proof",
            mode: .observer,
            metadata: ["surface": .string("mobile-web")]
        )
        XCTAssertEqual(mobileState.activeControllerID, "desktop-proof")
        XCTAssertEqual(mobileState.client?.promptInjection, false)
        XCTAssertEqual(mobileState.client?.permissionRouting, false)
        let peers = try await mobile.listLiveClients(sessionID: sessionID)
        XCTAssertEqual(Set(peers.map(\.clientID)), ["desktop-proof", "mobile-proof"])
        return ProofClients(desktop: desktop, mobile: mobile, sessionID: sessionID)
    }

    private static func emitMobileRemoteReceipt(
        initial: InitialProof,
        reconnect: ReconnectProof
    ) throws {
        let receipt: [String: Any] = [
            "cancel_latency_ms": initial.cancelLatencyMS.rounded(),
            "desktop_initial_event_latency_ms": initial.desktopLatencyMS.rounded(),
            "duplicate_event_count": reconnect.duplicateCount,
            "mobile_initial_event_latency_ms": initial.mobileLatencyMS.rounded(),
            "reconnect_event_count": reconnect.eventCount,
            "reconnect_latency_ms": reconnect.latencyMS.rounded(),
            "steering_ack_latency_ms": initial.steeringLatencyMS.rounded(),
            "takeover_ack_latency_ms": initial.takeoverLatencyMS.rounded()
        ]
        let receiptData = try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys])
        guard let receiptJSON = String(data: receiptData, encoding: .utf8) else {
            throw NSError(domain: "MobileRemoteProof", code: 1)
        }
        let output = Data("MOBILE_REMOTE_PROOF \(receiptJSON)\n".utf8)
        try FileHandle.standardOutput.write(contentsOf: output)
    }

}

extension LocalAgentServerClientReattachTests {
    // MARK: - Test scaffolding

    /// Spawn a real `harn serve api` against an unused port, wait for
    /// `/health`, then hand it to the closure. Tears the process down
    /// reliably whether the closure throws or succeeds.
    private func withTestHarnServer(
        apiKey: String? = nil,
        pipelineURL suppliedPipelineURL: URL? = nil,
        retainFailureLog: Bool = false,
        _ body: (TestHarnServer) async throws -> Void
    ) async throws {
        let binary = try SubprocessIntegrationTestSupport.requireResolved(
            HarnVMBridge.findHarnBinary(config: HarnVMConfig()),
            named: "harn"
        )

        let workspace = HarnCanonicalSessionStore.recordedRoot(FileManager.default.temporaryDirectory)
            .appendingPathComponent("burin-test-harn-server-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        let pipelineURL: URL
        if let suppliedPipelineURL {
            pipelineURL = workspace.appendingPathComponent("agent.harn")
            let fixture = try String(contentsOf: suppliedPipelineURL, encoding: .utf8)
            let release = workspace.appendingPathComponent(".mobile-remote-proof-release")
            try fixture.replacingOccurrences(
                of: "\"__MOBILE_REMOTE_PROOF_RELEASE_PATH__\"",
                with: SubprocessIntegrationTestSupport.harnStringLiteral(release.path)
            ).write(to: pipelineURL, atomically: true, encoding: .utf8)
        } else {
            pipelineURL = workspace.appendingPathComponent("agent.harn")
            try """
            pipeline default(harness: Harness, task: any) {
              harness.stdio.println("ack: ${task}")
            }
            """.write(to: pipelineURL, atomically: true, encoding: .utf8)
        }

        let port = try unusedPort()
        let logURL = workspace.appendingPathComponent("serve.log")
        // `createFile` is `@discardableResult` on Darwin but not in
        // swift-corelibs-foundation, so the bare call warns only on Linux.
        _ = FileManager.default.createFile(
            atPath: logURL.path, contents: Data(), attributes: [.posixPermissions: 0o600]
        )

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        var arguments = [
            "serve", "api",
            "--bind", "127.0.0.1:\(port)"
        ]
        arguments.append(pipelineURL.path)
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        env["HARN_PROJECT_ROOT"] = workspace.path
        env["HARN_STATE_DIR"] = workspace.appendingPathComponent(".harn").path
        if let apiKey {
            env["HARN_SERVE_API_KEY"] = apiKey
        }
        process.environment = env
        let logHandle = try FileHandle(forWritingTo: logURL)
        process.standardOutput = logHandle
        process.standardError = logHandle
        process.standardInput = FileHandle.nullDevice

        try process.run()
        var completed = false
        defer {
            Self.stopTestHarnServer(process)
            try? logHandle.close()
            if retainFailureLog, !completed {
                MobileRemoteProofDiagnostics.retainServerLog(logURL, pid: process.processIdentifier)
            }
        }

        let baseURL = URL(string: "http://127.0.0.1:\(port)")!
        try await waitForHealth(
            baseURL: baseURL,
            apiKey: apiKey,
            timeout: 12,
            logPath: logURL.path
        )

        let server = TestHarnServer(
            endpoint: baseURL,
            port: port,
            pid: process.processIdentifier,
            workspaceRoot: workspace.path,
            pipelinePath: pipelineURL.path,
            binaryPath: binary
        )
        try await body(server)
        completed = true
    }

    private static func stopTestHarnServer(_ process: Process) {
        if process.isRunning {
            kill(process.processIdentifier, SIGTERM)
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline, process.isRunning {
                // A defer cannot await; keep the existing bounded POSIX wait.
                usleep(50_000)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }

    private func waitForHealth(
        baseURL: URL,
        apiKey: String? = nil,
        timeout: TimeInterval,
        logPath: String
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let probe = await ExternalHarnRuntime.defaultHealthProbe(baseURL, apiKey)
            if probe.ok { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let log = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? "<no log>"
        let message = """
            harn serve api was present but never reported healthy within \(timeout)s.
            Log:
            \(log)
            """
        throw NSError(domain: "LocalAgentServerClientReattachTests", code: 4, userInfo: [
            NSLocalizedDescriptionKey: message
        ])
    }

    private static func firstSessionNotification(
        from recorder: NotificationRecorder,
        sessionID: String,
        timeoutNanoseconds: UInt64 = 5_000_000_000
    ) async throws -> (ACPNotification, Date) {
        let started = DispatchTime.now().uptimeNanoseconds
        while DispatchTime.now().uptimeNanoseconds - started < timeoutNanoseconds {
            if let observation = await recorder.first(sessionID: sessionID) {
                return (observation.notification, observation.observedAt)
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw MobileRemoteProofError.streamTimedOut
    }

    private static func eventID(from notification: ACPNotification) -> String? {
        notification.params?.objectValue?["update"]?["_meta"]?["harn"]?["eventId"]?.stringValue
    }

    private static func startWorkingTask(
        client: LocalAgentServerClient,
        sessionID: String,
        prompt: String
    ) async throws -> LocalAgentTask {
        let task = try await client.startTask(sessionID: sessionID, prompt: prompt)
        // HTTP 202 accepts the task before its prompt owns session controls.
        return try await waitForTask(client: client, taskID: task.id) {
            $0.status == "WORKING"
        }
    }

    private static func waitForTask(
        client: LocalAgentServerClient,
        taskID: String,
        timeout: TimeInterval = 5,
        matching isReady: @Sendable (LocalAgentTask) -> Bool
    ) async throws -> LocalAgentTask {
        let deadline = Date().addingTimeInterval(timeout)
        var task = try await client.fetchTask(taskID: taskID)
        while !isReady(task), !task.isTerminal, Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
            task = try await client.fetchTask(taskID: taskID)
        }
        guard isReady(task) else {
            throw MobileRemoteProofError.taskDidNotReachExpectedState(task.status)
        }
        return task
    }

    private static func waitForSessionEventsToSettle(
        client: LocalAgentServerClient,
        sessionID: String,
        timeout: TimeInterval = 3
    ) async throws -> [LocalAgentEvent] {
        let deadline = Date().addingTimeInterval(timeout)
        var previous: [LocalAgentEvent] = []
        var stableReads = 0
        while Date() < deadline {
            let current = try await client.listSessionEvents(sessionID: sessionID, limit: 500)
            if current.map(\.id) == previous.map(\.id), !current.isEmpty {
                stableReads += 1
                if stableReads >= 2 { return current }
            } else {
                stableReads = 0
                previous = current
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return previous
    }

    private static func waitForSessionEvents(
        client: LocalAgentServerClient,
        sessionID: String,
        afterEventID: String,
        timeout: TimeInterval = 5
    ) async throws -> [LocalAgentEvent] {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let events = try await client.listSessionEvents(
                sessionID: sessionID,
                limit: 500,
                afterEventID: afterEventID
            )
            if !events.isEmpty { return events }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw MobileRemoteProofError.streamTimedOut
    }

    /// Ask the kernel to pick an unused port by binding+closing, then
    /// hand the number back. Has a tiny TOCTOU window with the eventual
    /// re-bind in `harn serve api`, but tests run sequentially per
    /// XCTestCase, so collisions in practice are rare and the harn
    /// process itself will exit with a clear bind error if hit.
    private func unusedPort() throws -> Int {
        #if canImport(Darwin)
        let sockType = SOCK_STREAM
        #elseif canImport(Glibc)
        let sockType = Int32(SOCK_STREAM.rawValue)
        #else
        throw XCTSkip("no socket support")
        #endif
        let sock = socket(AF_INET, sockType, 0)
        guard sock >= 0 else {
            throw NSError(domain: "ReattachTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "socket() failed"
            ])
        }
        defer { close(sock) }
        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var copy = addr
        let bound = withUnsafePointer(to: &copy) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                #if canImport(Darwin)
                return Darwin.bind(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                #elseif canImport(Glibc)
                return Glibc.bind(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                #else
                return -1
                #endif
            }
        }
        guard bound == 0 else {
            throw NSError(domain: "ReattachTests", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "bind() failed"
            ])
        }
        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                getsockname(sock, sockPtr, &len)
            }
        }
        guard nameResult == 0 else {
            throw NSError(domain: "ReattachTests", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "getsockname() failed"
            ])
        }
        return Int(UInt16(bigEndian: boundAddr.sin_port))
    }
}

private struct TestHarnServer: Sendable {
    let endpoint: URL
    let port: Int
    let pid: Int32
    let workspaceRoot: String
    let pipelinePath: String
    let binaryPath: String
}

private struct SessionNotificationObservation: Sendable {
    let notification: ACPNotification
    let observedAt: Date
}

private actor NotificationRecorder {
    private var observations: [SessionNotificationObservation] = []

    func record(_ notification: ACPNotification) {
        observations.append(SessionNotificationObservation(
            notification: notification,
            observedAt: Date()
        ))
    }

    func first(sessionID: String) -> SessionNotificationObservation? {
        observations.first {
            $0.notification.params?.objectValue?["sessionId"]?.stringValue == sessionID
        }
    }
}

private enum MobileRemoteProofError: Error {
    case streamEnded
    case streamTimedOut
    case taskDidNotReachExpectedState(String?)
}

extension LocalAgentServerClientReattachTests {
    private static func assertCancelledTaskRejectsSteering(
        client: LocalAgentServerClient,
        taskID: String,
        status: String?
    ) async throws {
        XCTAssertEqual(status, "CANCELED")
        do {
            _ = try await client.sendTaskMessage(
                taskID: taskID,
                kind: .input,
                text: "A cancelled task must reject new steering."
            )
            XCTFail("terminal task accepted steering after cancellation")
        } catch let error as LocalAgentServerError {
            guard case .requestFailed(let statusCode, _) = error else { throw error }
            XCTAssertEqual(statusCode, 409)
        }
    }

    func testCanonicalRESTForkUsesAcknowledgedTipAndPreservesParent() async throws {
        try await withTestHarnServer { server in
            let parentID = UUID().uuidString
            let childID = UUID().uuidString
            let storePath = "/v1/session-store/sessions"
            var create = URLRequest(url: server.endpoint.appendingPathComponent(storePath))
            create.httpMethod = "POST"
            create.setValue("application/json", forHTTPHeaderField: "Content-Type")
            create.setValue(LocalAgentServerClient.defaultProtocolVersion, forHTTPHeaderField: "Harn-Agents-Protocol-Version")
            create.httpBody = try JSONSerialization.data(withJSONObject: [
                "id": parentID, "title": "Parent", "title_pinned": true, "cwd": server.workspaceRoot
            ])
            let (_, created) = try await URLSession.shared.data(for: create)
            XCTAssertEqual((created as? HTTPURLResponse)?.statusCode, 201)

            let client = LocalAgentServerClient(endpoint: server.endpoint)
            _ = try await client.appendCanonicalSessionEvent(
                sessionID: parentID, customType: "burin.fork.test",
                payload: ["transcript_event": .object(["text": .string("parent marker"), "role": .string("user")])]
            )
            var obsolete = URLRequest(url: server.endpoint.appendingPathComponent(storePath + "/\(parentID)/fork"))
            obsolete.httpMethod = "POST"
            obsolete.setValue("application/json", forHTTPHeaderField: "Content-Type")
            obsolete.setValue(LocalAgentServerClient.defaultProtocolVersion, forHTTPHeaderField: "Harn-Agents-Protocol-Version")
            obsolete.httpBody = try JSONSerialization.data(withJSONObject: ["at_event_id": 1, "child_session_id": "obsolete-child"])
            let (refusal, refused) = try await URLSession.shared.data(for: obsolete)
            XCTAssertEqual((refused as? HTTPURLResponse)?.statusCode, 422)
            XCTAssertTrue(try XCTUnwrap(String(data: refusal, encoding: .utf8)).contains("canonical_boundary"))
            try await client.forkCanonicalSession(
                request: .init(sourceSessionId: parentID, selection: .tip, branchName: "Rewind branch"),
                childSessionID: childID
            )
            let sessions = try HarnCanonicalSessionStore(projectRoot: URL(fileURLWithPath: server.workspaceRoot)).listSessions()
            let child = try XCTUnwrap(sessions.first { $0.id == childID })
            XCTAssertEqual(child.parentSessionID, parentID)
            XCTAssertEqual(child.title, "Rewind branch")
            XCTAssertEqual(sessions.first { $0.id == parentID }?.title, "Parent")
            let timeline = try await client.fetchCanonicalSessionTimeline(sessionID: childID)
            XCTAssertTrue(timeline.nodes.contains { $0.name == "parent marker" }, "the acknowledged parent prefix must reach the child")

            let refusedID = UUID().uuidString
            do {
                try await client.forkCanonicalSession(
                    request: .init(sourceSessionId: parentID, selection: .afterSourceEvent("unacknowledged")),
                    childSessionID: refusedID
                )
                XCTFail("an unacknowledged source must not silently select the tip")
            } catch HarnSessionForkError.unacknowledgedSelection {}
            XCTAssertFalse(try HarnCanonicalSessionStore(projectRoot: URL(fileURLWithPath: server.workspaceRoot))
                .listSessions().contains { $0.id == refusedID })
        }
    }
}
