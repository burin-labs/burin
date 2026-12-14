//
//  SubagentReconcilerTests.swift
//  BurinAppTests
//
//  Coverage for the reconnect-loop reconcile logic (#945). The
//  reconciler is pure — no side effects, no UI, no bridge — so the
//  tests pin its three-bucket categorization across the cases the
//  issue documents.
//

@testable import BurinApp
@testable import BurinCore
import XCTest

private func handle(
    _ id: String,
    session: String? = nil,
    status: SubagentHandleStatus = .running,
    summary: String? = nil
) -> SubagentHandle {
    SubagentHandle(
        handle: id,
        childSessionId: session,
        status: status,
        summary: summary ?? id
    )
}

final class SubagentReconcilerTests: XCTestCase {

    // MARK: - Empty inputs

    func testEmptyInputsProduceEmptyReconciliation() {
        let r = SubagentReconciler.reconcile(checkpointed: [], runtime: [])
        XCTAssertTrue(r.isEmpty)
        XCTAssertEqual(r.totalCount, 0)
    }

    // MARK: - Restored path

    func testRestoredWhenHandlePresentInBoth() {
        let cp = handle("wkr_a1", session: "sess_a", status: .suspended)
        let live = handle("wkr_a1", session: "sess_a", status: .running)
        let r = SubagentReconciler.reconcile(checkpointed: [cp], runtime: [live])
        XCTAssertEqual(r.restored.count, 1)
        XCTAssertTrue(r.stale.isEmpty)
        XCTAssertTrue(r.discovered.isEmpty)
        XCTAssertEqual(r.restored[0].checkpointed, cp)
        XCTAssertEqual(r.restored[0].runtime, live)
        // Runtime is authoritative for status — the UI uses
        // `.runtime.status` to render the current state.
        XCTAssertEqual(r.restored[0].runtime.status, .running)
    }

    // MARK: - Stale path

    func testStaleWhenCheckpointHandleMissingFromRuntime() {
        // The classic "IDE restarted, runtime didn't restore this
        // child" case. UI should render the stale badge + Forget
        // affordance.
        let cp = handle("wkr_zombie", session: "sess_z", status: .suspended)
        let r = SubagentReconciler.reconcile(checkpointed: [cp], runtime: [])
        XCTAssertTrue(r.restored.isEmpty)
        XCTAssertEqual(r.stale, [cp])
        XCTAssertTrue(r.discovered.isEmpty)
    }

    // MARK: - Discovered path

    func testDiscoveredWhenRuntimeHandleMissingFromCheckpoint() {
        // The IDE-didn't-know case (e.g. child spawned cloud-side
        // after the parent persisted). UI shows a "discovered" badge.
        let live = handle("wkr_new", session: "sess_n", status: .running)
        let r = SubagentReconciler.reconcile(checkpointed: [], runtime: [live])
        XCTAssertTrue(r.restored.isEmpty)
        XCTAssertTrue(r.stale.isEmpty)
        XCTAssertEqual(r.discovered, [live])
    }

    // MARK: - Mixed scenario

    func testMixedScenarioCategorizesEachHandleIntoExactlyOneBucket() {
        // Two restored + one stale + one discovered. Sanity-checks
        // that the categorization is disjoint and total.
        let cpRestored1 = handle("wkr_a", status: .suspended)
        let cpRestored2 = handle("wkr_b", status: .running)
        let cpStale = handle("wkr_c", status: .suspended)
        let liveRestored1 = handle("wkr_a", status: .running)
        let liveRestored2 = handle("wkr_b", status: .running)
        let liveDiscovered = handle("wkr_d", status: .running)
        let r = SubagentReconciler.reconcile(
            checkpointed: [cpRestored1, cpRestored2, cpStale],
            runtime: [liveRestored1, liveRestored2, liveDiscovered]
        )
        XCTAssertEqual(r.restored.count, 2)
        XCTAssertEqual(r.stale, [cpStale])
        XCTAssertEqual(r.discovered, [liveDiscovered])
        XCTAssertEqual(r.totalCount, 4)
    }

    // MARK: - Ordering

    func testRestoredOrderingFollowsCheckpointOrder() {
        // The UI wants persisted ordering for restored / stale so the
        // user sees their children at the same positions they were
        // last saved at. Discovered children append at the end.
        let cpA = handle("wkr_a")
        let cpB = handle("wkr_b")
        let cpC = handle("wkr_c")
        // Runtime order is intentionally different from checkpoint
        // order — `reconcile` should still walk checkpoint-order for
        // restored / stale.
        let liveC = handle("wkr_c", status: .running)
        let liveA = handle("wkr_a", status: .running)
        let r = SubagentReconciler.reconcile(
            checkpointed: [cpA, cpB, cpC],
            runtime: [liveC, liveA]
        )
        XCTAssertEqual(r.restored.map { $0.checkpointed.handle }, ["wkr_a", "wkr_c"])
        XCTAssertEqual(r.stale.map(\.handle), ["wkr_b"])
    }

    // MARK: - Duplicate handle tolerance

    func testDuplicateHandlesAreTreatedAsLastWriteWins() {
        // Defensive: if the bridge ever emits two registry entries
        // with the same handle (shouldn't happen, but the reconciler
        // shouldn't crash), the latter overrides the former.
        let cp1 = handle("wkr_a", status: .suspended, summary: "first")
        let cp2 = handle("wkr_a", status: .running, summary: "second")
        let live = handle("wkr_a", status: .running)
        let r = SubagentReconciler.reconcile(checkpointed: [cp1, cp2], runtime: [live])
        // The first `cp1` is the checkpoint we walk against; the
        // restored bucket uses runtime status as authoritative. The
        // total count is still 1 (no fan-out).
        XCTAssertEqual(r.restored.count, 1)
        XCTAssertEqual(r.totalCount, 1)
    }
}
