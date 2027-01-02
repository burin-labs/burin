import Foundation
import XCTest
@testable import BurinCore

/// The native notification path must project the payload that the generated
/// decoder admitted, never reinterpret an outer envelope or worker metadata.
final class HarnHostServerTypedTranscriptTests: XCTestCase {
    func testWorkerIdentityComesFromTypedPayloadNotMetadata() throws {
        let (server, _) = makeServer()
        let store = try XCTUnwrap(server.transcriptStore)
        let update = try workerUpdate(event: "WorkerSuspended", status: "suspended", metadata: [
            "workerId": .string("metadata-worker"),
            "workerName": .string("metadata-name"),
            "workerMode": .string("metadata-mode"),
            "snapshot_path": .string(".harn/workers/snapshot.json"),
            "suspension": .object([
                "reason": .string("Waiting for review"),
                "initiator": .string("operator"),
                "conditions": .object(["on_event": .string("user_resume")])
            ])
        ])
        send(update, to: server)

        let entry = try XCTUnwrap(store.subagentSuspension(for: "identity-worker-id"))
        XCTAssertNil(store.subagentSuspension(for: "metadata-worker"))
        XCTAssertEqual(entry.workerName, "canonical-worker")
        XCTAssertEqual(entry.mode, "sub_agent")
        XCTAssertEqual(entry.state, .suspended)
        XCTAssertEqual(entry.reason, "Waiting for review")
        XCTAssertEqual(entry.snapshotRef, ".harn/workers/snapshot.json")
        XCTAssertEqual(entry.conditions, .object(["on_event": .string("user_resume")]))
    }

    func testWorkerResumeCannotBeOverriddenBySuspensionMetadata() throws {
        let (server, _) = makeServer()
        let store = try XCTUnwrap(server.transcriptStore)
        let metadata: [String: ACPValue] = [
            "event": .string("WorkerSuspended"),
            "status": .string("suspended"),
            "suspension": .object([
                "reason": .string("Waiting for review"),
                "initiator": .string("self_initiated"),
                "conditions": .object(["on_event": .string("user_resume")])
            ])
        ]
        send(try workerUpdate(event: "WorkerSuspended", status: "suspended", metadata: metadata), to: server)
        XCTAssertEqual(store.subagentSuspension(for: "identity-worker-id")?.state, .parked)

        send(try workerUpdate(event: "WorkerResumed", status: "running", metadata: metadata), to: server)
        XCTAssertEqual(store.count, 1)
        let entry = try XCTUnwrap(store.subagentSuspension(for: "identity-worker-id"))
        XCTAssertEqual(entry.state, .resumed)
        XCTAssertEqual(entry.status, "running")
        XCTAssertEqual(entry.reason, "Waiting for review")
        XCTAssertEqual(entry.conditions, .object(["on_event": .string("user_resume")]))

        send(try workerUpdate(event: "WorkerCancelled", status: "cancelled", metadata: [:]), to: server)
        XCTAssertEqual(store.count, 1)
        XCTAssertEqual(store.subagentSuspension(for: "identity-worker-id")?.state, .cancelled)
    }

    func testOuterMetadataCannotReplaceTypedWorkerOrReminder() throws {
        let (server, delegate) = makeServer()
        let store = try XCTUnwrap(server.transcriptStore)
        let outer: ACPValue = .object(["harn": .object([
            "workerId": .string("outer-worker"),
            "event": .string("WorkerCancelled"),
            "status": .string("cancelled"),
            "reminder": .object([
                "reminderId": .string("outer-reminder"),
                "body": .string("outer body")
            ])
        ])])
        for update in [
            try workerUpdate(event: "WorkerSuspended", status: "suspended", metadata: [:]),
            try fixture("reminder_emitted")
        ] {
            server.handleNotification(method: "session/update", params: .object([
                "sessionId": .string("session"),
                "_meta": outer,
                "update": .object(update)
            ]))
        }

        XCTAssertEqual(store.subagentSuspension(for: "identity-worker-id")?.state, .suspended)
        XCTAssertNil(store.subagentSuspension(for: "outer-worker"))
        XCTAssertEqual(delegate.reminders.map(\.reminderID), ["identity-reminder-id"])
        XCTAssertEqual(delegate.reminders.map(\.body), ["identity-reminder-body"])
        XCTAssertEqual(store.entries.compactMap { entry -> String? in
            guard case .reminder(let reminder) = entry else { return nil }
            return reminder.reminderID
        }, ["identity-reminder-id"])
    }

    func testReminderReachesDelegateWithoutTranscriptStoreAndReplaysInPlace() throws {
        let (server, delegate) = makeServer()
        let store = try XCTUnwrap(server.transcriptStore)
        let update = try fixture("reminder_emitted")
        send(update, to: server)
        send(update, to: server)
        XCTAssertEqual(store.count, 1)
        let reminder = try XCTUnwrap(delegate.reminders.first)
        XCTAssertEqual(reminder.tags, ["identity-reminder-tag"])
        XCTAssertEqual(reminder.source, "hook")
        XCTAssertEqual(reminder.roleHint, "system")
        XCTAssertEqual(reminder.renderedRole, "system")
        XCTAssertNil(reminder.ttlTurnsRemaining)

        server.transcriptStore = nil
        send(update, to: server)
        XCTAssertEqual(delegate.reminders.count, 3)
        XCTAssertEqual(delegate.reminders.last?.reminderID, reminder.reminderID)
    }

    func testMalformedTypedPayloadIsRefusedBeforeTranscriptMutation() throws {
        let (server, delegate) = makeServer()
        let store = try XCTUnwrap(server.transcriptStore)
        for kind in ["worker_update", "reminder_emitted"] {
            var update = try fixture(kind)
            var body = try XCTUnwrap(update["_meta"]?["harn"]?.objectValue)
            body.removeValue(forKey: kind == "worker_update" ? "workerId" : "reminder")
            update["_meta"] = .object(["harn": .object(body)])
            send(update, to: server)
        }
        XCTAssertEqual(store.count, 0)
        XCTAssertTrue(delegate.reminders.isEmpty)
        XCTAssertEqual(delegate.notices.map(\.code), [
            "harn-session-update-contract", "harn-session-update-contract"
        ])
    }

    private func fixture(_ kind: String) throws -> [String: ACPValue] {
        try XCTUnwrap(TypedSessionUpdateTests.fixtures.first { $0.kind == kind }?.update)
    }

    func testTurnPhasesReportProgressWithoutPublishingTheCandidate() {
        let (server, delegate) = makeServer()
        for phase in ["generating", "verifying", "generating"] {
            var event: [String: ACPValue] = [
                "kind": .string("turn_phase_changed"),
                "sessionId": .string("s"),
                "phase": .string(phase)
            ]
            if phase == "verifying" { event["candidate_reply"] = .string("unverified draft") }
            server.handleNotification(method: "_harn/agentEvent", params: .object(event))
        }
        XCTAssertEqual(delegate.progressDescriptions, [
            HarnHostServer.turnRunningDescription, "Checking the answer...", HarnHostServer.turnRunningDescription
        ])
    }

    func testCompletedModulePreparationHandsTheStatusBackToTheTurn() throws {
        let (server, delegate) = makeServer()
        for (message, state) in [("Preparing modules", "started"), ("Modules prepared", "completed")] {
            var update = try fixture("progress")
            var body = try XCTUnwrap(update["_meta"]?["harn"]?.objectValue)
            body["phase"] = .string("module_preparation")
            body["message"] = .string(message)
            body["data"] = .object(["state": .string(state)])
            update["_meta"] = .object(["harn": .object(body)])
            send(update, to: server)
        }
        XCTAssertEqual(
            delegate.progressDescriptions,
            ["Preparing modules", HarnHostServer.turnRunningDescription]
        )
    }

    private func workerUpdate(
        event: String,
        status: String,
        metadata: [String: ACPValue]
    ) throws -> [String: ACPValue] {
        var update = try fixture("worker_update")
        var body = try XCTUnwrap(update["_meta"]?["harn"]?.objectValue)
        body["event"] = .string(event)
        body["status"] = .string(status)
        body["terminal"] = .bool(status == "cancelled")
        body["workerName"] = .string("canonical-worker")
        body["workerMode"] = .string("sub_agent")
        body["metadata"] = .object(metadata)
        update["_meta"] = .object(["harn": .object(body)])
        return update
    }

    private func send(_ update: [String: ACPValue], to server: HarnHostServer) {
        server.handleNotification(method: "session/update", params: .object(update))
    }

    private func makeServer() -> (HarnHostServer, TypedTranscriptDelegate) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("typed-transcript-\(UUID().uuidString)").path
        let delegate = TypedTranscriptDelegate()
        let server = HarnHostServer(
            context: AgentContext(projectRoot: root, task: "test"),
            environment: MinimalAgentEnvironment(projectRoot: root),
            delegate: delegate,
            pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        )
        let store = TranscriptStore()
        server.transcriptStore = store
        return (server, delegate)
    }
}

private final class TypedTranscriptDelegate: AgentDelegate {
    private struct State {
        var reminders: [ReminderEntry] = []
        var notices: [TranscriptNotice] = []
        var progressDescriptions: [String] = []
    }
    private let state = MutexBox(initialState: State())
    var reminders: [ReminderEntry] { state.withLock { $0.reminders } }
    var notices: [TranscriptNotice] { state.withLock { $0.notices } }
    var progressDescriptions: [String] { state.withLock { $0.progressDescriptions } }

    func agentDidUpdateProgress(_ progress: AgentProgress) {
        state.withLock { $0.progressDescriptions.append(progress.description) }
    }

    func agentDidEmitReminder(_ reminder: ReminderEntry) {
        state.withLock { $0.reminders.append(reminder) }
    }

    func agentDidReceiveNotice(_ notice: TranscriptNotice) {
        state.withLock { $0.notices.append(notice) }
    }
}
