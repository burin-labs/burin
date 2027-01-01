//
//  HarnDlqStoreTests.swift
//  BurinAppTests
//
//  Coverage for the DLQ-specific store integrations: error_class wiring from
//  Harn JSON, the spike-detector → NotificationManager bridge, bulk replay
//  and purge, replay-accepting-drift, and the conformance-fixture export.
//

#if DEBUG // uses applyTestState, which release builds leave out
import XCTest
import BurinCore
@testable import BurinApp
import AcceptanceSupport

@MainActor
final class HarnDlqStoreTests: XCTestCase {
    func testParsesErrorClassFromHarnJSON() async throws {
        let projectRoot = try makeProjectRoot()
        let cli = SidebarMockHarnCLI(
            versionOutput: "harn 0.8.5",
            inspectOutput: minimalInspectJSON,
            dlqOutput: """
            {
              "dispatcher_dlq_depth": 1,
              "pending_entries": 1,
              "entries": [
                {
                  "id": "dlq_a",
                  "event_id": "evt_a",
                  "binding_id": "alpha",
                  "provider": "github",
                  "kind": "github.issue",
                  "state": "pending",
                  "error": "provider returned 503 service unavailable",
                  "error_class": "provider_5xx",
                  "event": { "received_at": "2026-04-19T20:00:00Z", "provider_payload": {} },
                  "retry_history": []
                }
              ]
            }
            """
        )

        let store = makeStore(projectRoot: projectRoot, cli: cli)
        await store.refresh()

        XCTAssertEqual(store.dlqEntries.count, 1)
        XCTAssertEqual(store.dlqEntries.first?.errorClass, "provider_5xx")
    }

    func testFallsBackToLocalClassifierWhenJSONOmitsErrorClass() async throws {
        let projectRoot = try makeProjectRoot()
        let cli = SidebarMockHarnCLI(
            versionOutput: "harn 0.8.4",
            inspectOutput: minimalInspectJSON,
            dlqOutput: """
            {
              "dispatcher_dlq_depth": 1,
              "pending_entries": 1,
              "entries": [
                {
                  "id": "dlq_b",
                  "event_id": "evt_b",
                  "binding_id": "alpha",
                  "provider": "github",
                  "kind": "github.issue",
                  "state": "pending",
                  "error": "handler timed out after wall-clock deadline",
                  "event": { "received_at": "2026-04-19T20:00:00Z", "provider_payload": {} },
                  "retry_history": []
                }
              ]
            }
            """
        )

        let store = makeStore(projectRoot: projectRoot, cli: cli)
        await store.refresh()

        XCTAssertEqual(store.dlqEntries.first?.errorClass, "handler_timeout")
    }

    func testCountsByErrorClassAreOrderedAndExhaustive() async throws {
        let store = HarnOrchestratorSidebarStore()
        store.applyTestState(
            runtimeState: .running(bind: "127.0.0.1:9999"),
            dlqEntries: [
                makeEntry(id: "1", errorClass: "provider_5xx"),
                makeEntry(id: "2", errorClass: "provider_5xx"),
                makeEntry(id: "3", errorClass: "handler_timeout"),
                makeEntry(id: "4", errorClass: "unknown")
            ]
        )

        let counts = store.dlqCountsByErrorClass
        XCTAssertEqual(counts.map(\.errorClass), ["provider_5xx", "handler_timeout", "unknown"])
        XCTAssertEqual(counts.map(\.count), [2, 1, 1])
    }

    func testSpikeDetectorEmitsAppNotificationOnRefresh() async throws {
        let projectRoot = try makeProjectRoot()
        let receivedAt = ISO8601DateFormatter().string(from: Date())
        let entries: [String] = (0..<6).map { idx in
            """
            {
              "id": "dlq_\(idx)",
              "event_id": "evt_\(idx)",
              "binding_id": "alpha",
              "provider": "github",
              "kind": "github.issue",
              "state": "pending",
              "error": "boom",
              "error_class": "unknown",
              "event": { "received_at": "\(receivedAt)", "provider_payload": {} },
              "retry_history": []
            }
            """
        }
        let cli = SidebarMockHarnCLI(
            versionOutput: "harn 0.8.5",
            inspectOutput: minimalInspectJSON,
            dlqOutput: """
            {
              "dispatcher_dlq_depth": 6,
              "pending_entries": 6,
              "entries": [\(entries.joined(separator: ","))]
            }
            """
        )

        let notifications = TestNotificationManager()
        let store = makeStore(projectRoot: projectRoot, cli: cli, notificationManager: notifications)
        await store.refresh()

        let spikeNotifications = notifications.notifications.filter { $0.message.contains("DLQ rate spike") }
        XCTAssertEqual(spikeNotifications.count, 1)
    }

    func testReplayAcceptingDriftEmitsAuditNotification() async throws {
        let projectRoot = try makeProjectRoot()
        let cli = SidebarMockHarnCLI(
            versionOutput: "harn 0.8.5",
            inspectOutput: minimalInspectJSON,
            dlqOutput: oneDLQEntry,
            replayOutput: """
            {
              "binding_id": "alpha",
              "binding_version": 1,
              "event_id": "evt_a",
              "status": "succeeded",
              "result": null
            }
            """
        )
        let notifications = TestNotificationManager()
        let store = makeStore(projectRoot: projectRoot, cli: cli, notificationManager: notifications)
        await store.refresh()

        let entry = try XCTUnwrap(store.dlqEntries.first)
        await store.replayAcceptingDrift(entry: entry)

        XCTAssertNil(store.lastError)
        XCTAssertTrue(notifications.notifications.contains(where: { $0.message.contains("accepting input drift") }))
    }

    func testExportAsFixtureWritesFile() async throws {
        let projectRoot = try makeProjectRoot()
        let cli = SidebarMockHarnCLI(versionOutput: "harn 0.8.5", inspectOutput: minimalInspectJSON, dlqOutput: oneDLQEntry)
        let store = makeStore(projectRoot: projectRoot, cli: cli)
        await store.refresh()

        let entry = try XCTUnwrap(store.dlqEntries.first)
        let result = store.exportAsFixture(entry: entry)
        switch result {
        case .success(let path):
            XCTAssertTrue(FileManager.default.fileExists(atPath: path))
            let contents = try String(contentsOfFile: path)
            XCTAssertTrue(contents.contains("trigger_id = \"alpha\""))
            XCTAssertTrue(contents.contains("error_class = \"unknown\""))
        case .failure(let error):
            XCTFail("expected success, got \(error)")
        }
    }

    func testBulkReplayRecordsPerEntryFailures() async throws {
        let projectRoot = try makeProjectRoot()
        let cli = SidebarMockHarnCLI(
            versionOutput: "harn 0.8.5",
            inspectOutput: minimalInspectJSON,
            dlqOutput: """
            {
              "dispatcher_dlq_depth": 2,
              "pending_entries": 2,
              "entries": [
                {
                  "id": "dlq_pass",
                  "event_id": "evt_pass",
                  "binding_id": "alpha",
                  "provider": "github",
                  "kind": "github.issue",
                  "state": "pending",
                  "error": "boom",
                  "error_class": "unknown",
                  "event": { "received_at": "2026-04-19T20:00:00Z", "provider_payload": {} },
                  "retry_history": []
                },
                {
                  "id": "dlq_fail",
                  "event_id": "evt_fail",
                  "binding_id": "alpha",
                  "provider": "github",
                  "kind": "github.issue",
                  "state": "pending",
                  "error": "boom",
                  "error_class": "unknown",
                  "event": { "received_at": "2026-04-19T20:00:00Z", "provider_payload": {} },
                  "retry_history": []
                }
              ]
            }
            """,
            replayBehavior: { eventID in
                if eventID == "evt_fail" {
                    return SidebarMockHarnCLI.ReplayCanned(
                        output: """
                        {
                          "binding_id": "alpha",
                          "binding_version": 1,
                          "event_id": "evt_fail",
                          "status": "failed",
                          "error": "downstream still 503"
                        }
                        """,
                        exitCode: 0
                    )
                }
                return SidebarMockHarnCLI.ReplayCanned(
                    output: """
                    {
                      "binding_id": "alpha",
                      "binding_version": 1,
                      "event_id": "\(eventID)",
                      "status": "succeeded",
                      "result": null
                    }
                    """,
                    exitCode: 0
                )
            }
        )

        let store = makeStore(projectRoot: projectRoot, cli: cli)
        await store.refresh()
        XCTAssertEqual(store.dlqEntries.count, 2)
        store.dlqMultiSelection = Set(store.dlqEntries.map(\.id))

        let outcome = await store.replaySelectedDlqEntries()
        XCTAssertEqual(outcome.succeeded, 1)
        XCTAssertEqual(outcome.failureCount, 1)
        XCTAssertEqual(outcome.failed.first?.id, "dlq_fail")
    }

    func testBulkActionsScopeToVisibleFilteredSelection() async throws {
        let projectRoot = try makeProjectRoot()
        let replayCalls = MutexBox<[String]>(initialState: [])
        let cli = SidebarMockHarnCLI(
            versionOutput: "harn 0.8.5",
            inspectOutput: minimalInspectJSON,
            dlqOutput: """
            {
              "dispatcher_dlq_depth": 2,
              "pending_entries": 2,
              "entries": [
                {
                  "id": "dlq_alpha",
                  "event_id": "evt_alpha",
                  "binding_id": "alpha",
                  "provider": "github",
                  "kind": "github.issue",
                  "state": "pending",
                  "error": "boom",
                  "error_class": "provider_5xx",
                  "event": { "received_at": "2026-04-19T20:00:00Z", "provider_payload": {} },
                  "retry_history": []
                },
                {
                  "id": "dlq_beta",
                  "event_id": "evt_beta",
                  "binding_id": "beta",
                  "provider": "linear",
                  "kind": "linear.issue",
                  "state": "pending",
                  "error": "handler timed out",
                  "error_class": "handler_timeout",
                  "event": { "received_at": "2026-04-19T20:00:00Z", "provider_payload": {} },
                  "retry_history": []
                }
              ]
            }
            """,
            replayBehavior: { eventID in
                replayCalls.withLock { $0.append(eventID) }
                return SidebarMockHarnCLI.ReplayCanned(
                    output: """
                    {
                      "binding_id": "alpha",
                      "binding_version": 1,
                      "event_id": "\(eventID)",
                      "status": "succeeded",
                      "result": null
                    }
                    """,
                    exitCode: 0
                )
            }
        )

        let store = makeStore(projectRoot: projectRoot, cli: cli)
        await store.refresh()

        store.dlqMultiSelection = Set(store.dlqEntries.map(\.id))
        store.dlqFilterErrorClass = "handler_timeout"

        let outcome = await store.replaySelectedDlqEntries()
        XCTAssertEqual(outcome.succeeded, 1)
        let recorded = replayCalls.withLock { $0 }
        XCTAssertEqual(recorded, ["evt_beta"])
    }

    func testBulkPurgeClearsSelection() async throws {
        let projectRoot = try makeProjectRoot()
        let cli = SidebarMockHarnCLI(versionOutput: "harn 0.8.5", inspectOutput: minimalInspectJSON, dlqOutput: oneDLQEntry)
        let store = makeStore(projectRoot: projectRoot, cli: cli)
        await store.refresh()

        store.dlqMultiSelection = Set(store.dlqEntries.map(\.id))
        let outcome = await store.purgeSelectedDlqEntries()
        XCTAssertEqual(outcome.succeeded, 1)
        XCTAssertTrue(store.dlqMultiSelection.isEmpty)
    }

    // MARK: helpers

    private let minimalInspectJSON = """
    {
      "snapshot": { "status": "running", "bind": "127.0.0.1:8080" },
      "bindings": [],
      "activations": [],
      "recent_dispatches": []
    }
    """

    private let oneDLQEntry = """
    {
      "dispatcher_dlq_depth": 1,
      "pending_entries": 1,
      "entries": [
        {
          "id": "dlq_a",
          "event_id": "evt_a",
          "binding_id": "alpha",
          "provider": "github",
          "kind": "github.issue",
          "state": "pending",
          "error": "boom",
          "error_class": "unknown",
          "event": { "received_at": "2026-04-19T20:00:00Z", "provider_payload": {} },
          "retry_history": []
        }
      ]
    }
    """

    private func makeStore(
        projectRoot: URL,
        cli: SidebarMockHarnCLI,
        notificationManager: TestNotificationManager? = nil
    ) -> HarnOrchestratorSidebarStore {
        let store = HarnOrchestratorSidebarStore(
            binaryResolver: { _ in "/tmp/mock-harn" },
            trustsFolder: { _ in true },
            environmentProvider: { _ in [:] },
            fileExists: { FileManager.default.fileExists(atPath: $0) },
            commandRunner: { binaryPath, arguments, projectRoot, environment in
                await cli.run(
                    binaryPath: binaryPath,
                    arguments: arguments,
                    projectRoot: projectRoot,
                    environment: environment
                )
            },
            healthProbe: { _ in true },
            notificationManager: notificationManager?.shim,
            dlqSpikeDetector: HarnDlqSpikeDetector(windowSeconds: 300, entryThreshold: 5)
        )
        store.configure(projectRoot: projectRoot.path)
        return store
    }

    private func makeProjectRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "package = \"dlq-tests\"\n".write(
            to: root.appendingPathComponent("harn.toml"),
            atomically: true,
            encoding: .utf8
        )
        return root
    }

    private func makeEntry(id: String, errorClass: String) -> HarnDlqEntry {
        HarnDlqEntry(
            id: id,
            eventId: "evt_\(id)",
            triggerId: "alpha",
            provider: "github",
            kind: "github.issue",
            state: "pending",
            error: "boom",
            errorClass: errorClass,
            receivedAt: "2026-04-19T20:00:00Z",
            attemptCount: 1,
            payloadPretty: "{}",
            eventPretty: "{}",
            retryHistory: [],
            rawJSON: "{}"
        )
    }
}

@MainActor
final class TestNotificationManager {
    let shim: NotificationManager

    var notifications: [AppNotification] { shim.notifications }

    init() {
        self.shim = NotificationManager(
            defaults: TestUserDefaults.suite("test.dlq.\(UUID().uuidString)") ?? .standard,
            localNotificationDeliverer: SilentDeliverer()
        )
    }

    private struct SilentDeliverer: LocalNotificationDelivering {
        func deliver(_ notification: LocalNotification) { }
    }
}
#endif
