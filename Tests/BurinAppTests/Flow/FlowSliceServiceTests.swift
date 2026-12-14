import XCTest
import CollaborationEngine
@testable import BurinApp
@testable import BurinCore

@MainActor
final class FlowSliceServiceTests: XCTestCase {

    func testServiceUpsertsProposalsFromHubInUpdatedAtOrder() async throws {
        let hub = HarnFlowSliceHub()
        let service = FlowSliceService(hub: hub)
        service.configure(projectRoot: "/tmp/project")

        let older = makeProposal(id: "s-1", projectRoot: "/tmp/project", updatedAt: "2026-04-27T12:00:00Z")
        let newer = makeProposal(id: "s-2", projectRoot: "/tmp/project", updatedAt: "2026-04-27T13:00:00Z")
        hub.emitProposed(older)
        hub.emitProposed(newer)

        // Drain @MainActor task queue used by the hub-listener bridge.
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(service.proposals.map(\.id), ["s-2", "s-1"])
        XCTAssertEqual(service.selectedSliceID, "s-1")
    }

    func testServiceForwardsAcceptDecisionThroughHub() async throws {
        let hub = HarnFlowSliceHub()
        let captured = LockedCapture<FlowSliceDecision>()
        _ = hub.registerDecisionSink(projectRoot: "/tmp/project") { decision in
            captured.append(decision)
        }

        let service = FlowSliceService(hub: hub)
        service.configure(projectRoot: "/tmp/project")

        let proposal = makeProposal(id: "s-1", projectRoot: "/tmp/project", updatedAt: "2026-04-27T12:00:00Z")
        hub.emitProposed(proposal)
        await Task.yield()
        await Task.yield()

        service.selectedSliceID = "s-1"
        service.submitAccept()

        XCTAssertEqual(captured.values.count, 1)
        XCTAssertEqual(captured.values.first?.kind, .accept)
        XCTAssertEqual(service.selectedProposal?.state, .approved)
        XCTAssertEqual(service.selectedProposal?.approvalChain.last?.role, .human)
        XCTAssertEqual(service.selectedProposal?.approvalChain.last?.decision, .accepted)
    }

    func testConfigureClearsPendingDecisionFromPreviousProject() async throws {
        let hub = HarnFlowSliceHub()
        let service = FlowSliceService(hub: hub)
        service.configure(projectRoot: "/tmp/project")

        let proposal = makeProposal(id: "s-1", projectRoot: "/tmp/project", updatedAt: "2026-04-27T12:00:00Z")
        hub.emitProposed(proposal)
        await Task.yield()
        await Task.yield()

        service.selectedSliceID = "s-1"
        service.submitAccept()
        XCTAssertEqual(service.pendingDecisionSliceID, "s-1")

        service.configure(projectRoot: "/tmp/other-project")

        XCTAssertNil(service.pendingDecisionSliceID)
    }

    func testClearDropsPendingDecision() async throws {
        let hub = HarnFlowSliceHub()
        let service = FlowSliceService(hub: hub)
        service.configure(projectRoot: "/tmp/project")

        let proposal = makeProposal(id: "s-1", projectRoot: "/tmp/project", updatedAt: "2026-04-27T12:00:00Z")
        hub.emitProposed(proposal)
        await Task.yield()
        await Task.yield()

        service.selectedSliceID = "s-1"
        service.submitAccept()
        XCTAssertEqual(service.pendingDecisionSliceID, "s-1")

        service.clear()

        XCTAssertNil(service.pendingDecisionSliceID)
    }

    func testRequestChangesRequiresComment() async throws {
        let hub = HarnFlowSliceHub()
        let service = FlowSliceService(hub: hub)
        service.configure(projectRoot: "/tmp/project")
        let proposal = makeProposal(id: "s-1", projectRoot: "/tmp/project", updatedAt: "2026-04-27T12:00:00Z")
        hub.emitProposed(proposal)
        await Task.yield()
        await Task.yield()
        service.selectedSliceID = "s-1"

        service.submitRequestChanges()
        XCTAssertNotNil(service.lastError)

        service.requestChangesDraft = "Tighten the cap further."
        service.submitRequestChanges()
        XCTAssertNil(service.lastError)
        XCTAssertEqual(service.selectedProposal?.state, .changesRequested)
    }

    func testConflictResolutionForwardsDecisionAndRemovesConflictOptimistically() async throws {
        let hub = HarnFlowSliceHub()
        let captured = LockedCapture<FlowConflictDecision>()
        _ = hub.registerConflictDecisionSink(projectRoot: "/tmp/project") { decision in
            captured.append(decision)
        }

        let service = FlowSliceService(hub: hub)
        service.configure(projectRoot: "/tmp/project")
        let conflict = makeConflict()
        let proposal = makeProposal(
            id: "s-1",
            projectRoot: "/tmp/project",
            updatedAt: "2026-04-27T12:00:00Z",
            conflicts: [conflict]
        )
        hub.emitProposed(proposal)
        await Task.yield()
        await Task.yield()

        service.selectedSliceID = "s-1"
        service.submitConflictResolution(conflict, kind: .acceptBoth)

        XCTAssertEqual(captured.values.count, 1)
        XCTAssertEqual(captured.values.first?.kind, .acceptBoth)
        XCTAssertEqual(captured.values.first?.conflictId, conflict.id)
        XCTAssertTrue(service.selectedProposal?.conflicts.isEmpty ?? false)
        XCTAssertEqual(service.selectedProposal?.receipts.last?.kind, "flow_conflict_resolution")
    }

    func testWithdrawDropsProposalAndUpdatesSelection() async throws {
        let hub = HarnFlowSliceHub()
        let service = FlowSliceService(hub: hub)
        service.configure(projectRoot: "/tmp/project")

        let first = makeProposal(id: "s-1", projectRoot: "/tmp/project", updatedAt: "2026-04-27T12:00:00Z")
        let second = makeProposal(id: "s-2", projectRoot: "/tmp/project", updatedAt: "2026-04-27T11:00:00Z")
        hub.emitProposed(first)
        hub.emitProposed(second)
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(service.selectedSliceID, "s-1")
        hub.emitWithdrawn(sliceId: "s-1")
        await Task.yield()
        await Task.yield()

        XCTAssertFalse(service.proposals.contains(where: { $0.id == "s-1" }))
        XCTAssertEqual(service.selectedSliceID, "s-2")
    }

    private func makeProposal(
        id: String,
        projectRoot: String,
        updatedAt: String,
        conflicts: [FlowConflict] = []
    ) -> FlowSliceProposal {
        FlowSliceProposal(
            id: id,
            projectRoot: projectRoot,
            title: "Test slice \(id)",
            state: .proposed,
            captain: FlowSliceCaptainIdentity(principal: "captain", persona: "ship-captain-v0"),
            conflicts: conflicts,
            createdAt: "2026-04-27T11:00:00Z",
            updatedAt: updatedAt
        )
    }

    private func makeConflict() -> FlowConflict {
        FlowConflict(
            conflictId: "conflict-1",
            atomA: makeAtom(id: "a", persona: "fixer"),
            atomB: makeAtom(id: "b", persona: "archivist"),
            overlapKind: .nonOverlapping,
            suggestedResolutions: [
                FlowConflictSuggestedResolution(kind: .acceptBoth, isRecommended: true)
            ],
            summary: "Commutes"
        )
    }

    private func makeAtom(id: String, persona: String) -> FlowSliceAtomEntry {
        FlowSliceAtomEntry(
            atomId: String(repeating: id, count: 64),
            sequence: 0,
            displayPath: "src/file.swift",
            summary: "Summary",
            principal: "agent-\(id)",
            persona: persona,
            hunks: []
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
