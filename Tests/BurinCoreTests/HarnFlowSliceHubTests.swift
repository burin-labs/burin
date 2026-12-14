import XCTest
import CollaborationEngine
@testable import BurinCore

final class HarnFlowSliceHubTests: XCTestCase {

    func testBuffersProposalUntilMatchingProjectListenerRegisters() throws {
        let hub = HarnFlowSliceHub()
        let proposal = makeProposal(id: "s-1", projectRoot: "/tmp/project")

        hub.emitProposed(proposal)
        XCTAssertEqual(hub.bufferedCount(), 1)

        let received = LockedCapture<HarnFlowSliceHub.Event>()
        _ = hub.register(projectRoot: "/tmp/project") { event in received.append(event) }

        XCTAssertEqual(received.values.count, 1)
        XCTAssertEqual(received.values.first?.sliceId, "s-1")
        XCTAssertEqual(hub.bufferedCount(), 0)
    }

    func testBroadcastsProposalToMultipleListenersByProjectRoot() throws {
        let hub = HarnFlowSliceHub()
        let projectRoot = "/tmp/project"
        let received = LockedCapture<HarnFlowSliceHub.Event>()
        _ = hub.register(projectRoot: projectRoot) { event in received.append(event) }
        _ = hub.register(projectRoot: nil) { event in received.append(event) }

        let proposal = makeProposal(id: "s-1", projectRoot: projectRoot)
        hub.emitProposed(proposal)
        hub.emitUpdated(proposal)
        hub.emitWithdrawn(sliceId: "s-1", reason: "rolled back")

        XCTAssertEqual(received.values.count, 6)
        XCTAssertEqual(hub.bufferedCount(), 0)
    }

    func testWithdrawnEventDeliversWithoutProjectRootFiltering() throws {
        let hub = HarnFlowSliceHub()
        let received = LockedCapture<HarnFlowSliceHub.Event>()
        _ = hub.register(projectRoot: "/tmp/project") { event in received.append(event) }

        hub.emitWithdrawn(sliceId: "ghost", reason: nil)

        XCTAssertEqual(received.values.count, 1)
        XCTAssertEqual(received.values.first?.sliceId, "ghost")
    }

    func testSubmitDecisionFanoutsToMatchingDecisionSinks() throws {
        let hub = HarnFlowSliceHub()
        let captured = LockedCapture<FlowSliceDecision>()

        _ = hub.registerDecisionSink(projectRoot: "/tmp/project") { decision in
            captured.append(decision)
        }
        _ = hub.registerDecisionSink(projectRoot: "/tmp/other") { decision in
            captured.append(decision)
        }

        let decision = FlowSliceDecision(
            sliceId: "s-1",
            kind: .accept,
            principal: "riley",
            timestamp: "2026-04-27T12:00:00Z"
        )
        hub.submitDecision(decision, projectRoot: "/tmp/project")

        XCTAssertEqual(captured.values.count, 1)
        XCTAssertEqual(captured.values.first?.sliceId, "s-1")
    }

    func testSubmitConflictDecisionFanoutsToMatchingDecisionSinks() throws {
        let hub = HarnFlowSliceHub()
        let captured = LockedCapture<FlowConflictDecision>()

        _ = hub.registerConflictDecisionSink(projectRoot: "/tmp/project") { decision in
            captured.append(decision)
        }
        _ = hub.registerConflictDecisionSink(projectRoot: "/tmp/other") { decision in
            captured.append(decision)
        }

        let decision = FlowConflictDecision(
            sliceId: "s-1",
            conflictId: "conflict-1",
            kind: .acceptBoth,
            principal: "riley",
            timestamp: "2026-04-27T12:00:00Z"
        )
        hub.submitConflictDecision(decision, projectRoot: "/tmp/project")

        XCTAssertEqual(captured.values.count, 1)
        XCTAssertEqual(captured.values.first?.conflictId, "conflict-1")
        XCTAssertEqual(captured.values.first?.kind, .acceptBoth)
    }

    private func makeProposal(id: String, projectRoot: String) -> FlowSliceProposal {
        FlowSliceProposal(
            id: id,
            projectRoot: projectRoot,
            title: "test",
            state: .proposed,
            captain: FlowSliceCaptainIdentity(principal: "captain", persona: "ship-captain-v0"),
            createdAt: "2026-04-27T12:00:00Z",
            updatedAt: "2026-04-27T12:00:00Z"
        )
    }
}

private final class LockedCapture<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Value] = []

    var values: [Value] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ value: Value) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }
}
