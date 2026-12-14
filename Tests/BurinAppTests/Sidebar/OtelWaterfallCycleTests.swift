import XCTest
@testable import BurinApp

/// Regression coverage for cyclic `parent_span_id` graphs. A back-edge among
/// present spans — reachable from a real root — used to drive
/// `SpanWaterfallRow.appendRows` into unbounded recursion, hanging the IDE.
///
/// Encoding a genuine cycle requires a repeated span id (an adversarial or
/// malformed trace): `root -> a -> b`, plus a second span that also reports
/// id `"a"` but is parented by `"b"`, closing the `b -> a` back-edge. Pre-fix
/// `rows(from:)` recurses forever on this input; the visited-set guard makes it
/// terminate and emit each distinct span exactly once.
final class OtelWaterfallCycleTests: XCTestCase {
    /// `root -> a -> b` with a `b -> a` back-edge (the duplicate span id "a").
    private let cyclicFixture = """
    [
      {"span_id": "root", "parent_span_id": null, "name": "root", "start_ms": 0, "end_ms": 100, "status": "OK", "attributes": {}},
      {"span_id": "a", "parent_span_id": "root", "name": "a", "start_ms": 1, "end_ms": 90, "status": "OK", "attributes": {}},
      {"span_id": "b", "parent_span_id": "a", "name": "b", "start_ms": 2, "end_ms": 80, "status": "OK", "attributes": {}},
      {"span_id": "a", "parent_span_id": "b", "name": "a-back-edge", "start_ms": 3, "end_ms": 70, "status": "OK", "attributes": {}}
    ]
    """

    func testCyclicParentGraphTerminatesAndEmitsEachSpanOnce() throws {
        let spans = try JSONDecoder().decode([SpanSummary].self, from: Data(cyclicFixture.utf8))
        XCTAssertEqual(spans.count, 4, "fixture intentionally repeats span id \"a\" to close the cycle")

        // Before the visited-set guard this call recurses forever and never
        // returns; reaching the assertions at all proves termination.
        let rows = SpanWaterfallRow.rows(from: spans)

        // Each distinct span id is emitted exactly once; the duplicate "a"
        // reached via the back-edge is skipped rather than re-expanded.
        let emittedIDs = rows.map(\.span.spanID)
        XCTAssertEqual(emittedIDs, ["root", "a", "b"])
        XCTAssertEqual(rows.map(\.depth), [0, 1, 2])
        XCTAssertEqual(Set(emittedIDs).count, emittedIDs.count, "no span id may be emitted twice")
    }

    /// A normal acyclic tree is unaffected by the cycle guard: every span is
    /// emitted once, in DFS pre-order, with correct depths.
    func testAcyclicTreeIsUnchangedByTheGuard() throws {
        let fixture = """
        [
          {"span_id": "r", "parent_span_id": null, "name": "r", "start_ms": 0, "end_ms": 100, "status": "OK", "attributes": {}},
          {"span_id": "c1", "parent_span_id": "r", "name": "c1", "start_ms": 1, "end_ms": 50, "status": "OK", "attributes": {}},
          {"span_id": "c2", "parent_span_id": "r", "name": "c2", "start_ms": 2, "end_ms": 60, "status": "OK", "attributes": {}},
          {"span_id": "g", "parent_span_id": "c1", "name": "g", "start_ms": 3, "end_ms": 40, "status": "OK", "attributes": {}}
        ]
        """
        let spans = try JSONDecoder().decode([SpanSummary].self, from: Data(fixture.utf8))
        let rows = SpanWaterfallRow.rows(from: spans)
        XCTAssertEqual(rows.map(\.span.spanID), ["r", "c1", "g", "c2"])
        XCTAssertEqual(rows.map(\.depth), [0, 1, 2, 1])
        XCTAssertEqual(rows.count, spans.count)
    }
}
