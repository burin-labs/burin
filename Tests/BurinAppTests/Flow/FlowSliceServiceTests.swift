import AppKit
import SwiftUI
import ViewInspector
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

    func testOnlyProposalsWaitingForThisPersonArePending() async throws {
        let hub = HarnFlowSliceHub()
        let service = FlowSliceService(hub: hub)
        service.configure(projectRoot: "/tmp/project")
        for id in ["accept", "changes", "later", "open"] {
            hub.emitProposed(makeProposal(id: id, projectRoot: "/tmp/project", updatedAt: "2026-04-27T12:00:00Z"))
        }
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(service.pendingProposals.count, 4)

        service.selectedSliceID = "accept"
        service.submitAccept()
        service.selectedSliceID = "changes"
        service.requestChangesDraft = "Split this up."
        service.submitRequestChanges()
        service.selectedSliceID = "later"
        service.submitDeferReview()

        XCTAssertEqual(service.pendingProposals.map(\.id), ["open"])

        // The tab sits in the "..." menu, which has to say that something waits.
        let sidebar = ProjectSidebarView(
            fileSystem: FileSystemModel(), selectedFilePath: .constant(nil), highlightedDirectoryPath: .constant(nil),
            orchestratorStore: HarnOrchestratorSidebarStore(), proposalStore: WorkflowProposalSidebarStore(),
            taskStore: BackgroundTaskStore(), crystallizationStore: CrystallizationInboxStore(),
            sliceService: service, selectedTab: .constant(.files))
        let texts = try sidebar.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("1"), "The button shows no count.")
        XCTAssertTrue(texts.contains("Recorded changes (1)"))
    }

    /// The person must be able to reach every button, whatever width they chose.
    func testAProposalFitsTheNarrowestSidebar() async throws {
        let hub = HarnFlowSliceHub()
        let service = FlowSliceService(hub: hub)
        service.configure(projectRoot: "/tmp/project")
        hub.emitProposed(makeProposal(
            id: "s-1", projectRoot: "/tmp/project", updatedAt: "2026-04-27T12:00:00Z", conflicts: [makeConflict()]))
        await Task.yield()
        await Task.yield()
        XCTAssertNotNil(service.selectedProposal)

        let hosting = NSHostingView(rootView: FlowSliceView(service: service))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 220, height: 760),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.contentView = nil }
        hosting.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(hosting.fittingSize.width, 220)

        // Accept is off, and both the page and VoiceOver say why.
        let page = try FlowSliceView(service: service).inspect()
        let reason = L10n.FlowSliceReview.conflictsBlockAcceptHint
        XCTAssertNoThrow(try page.find(text: reason))
        XCTAssertNoThrow(try page.find(text: "Conflicts: 1"), "The row must name what it counts.")
        let accept = try page.find(viewWithAccessibilityIdentifier: "flow.accept")
        XCTAssertTrue(accept.isDisabled())
        XCTAssertEqual(try accept.accessibilityHint().string(), reason)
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
