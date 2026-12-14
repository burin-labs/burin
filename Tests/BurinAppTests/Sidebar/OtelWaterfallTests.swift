@testable import BurinApp
@testable import BurinCore
import XCTest

final class OtelWaterfallTests: XCTestCase {
    func testSpanFixtureBuildsExpectedTreeAndDurations() throws {
        let spans = try JSONDecoder().decode([SpanSummary].self, from: Data(threeSpanFixture.utf8))
        let rows = SpanWaterfallRow.rows(from: spans)

        XCTAssertEqual(rows.map(\.span.name), ["ingest", "dispatch", "handler"])
        XCTAssertEqual(rows.map(\.depth), [0, 1, 1])
        XCTAssertEqual(rows.map(\.span.durationMs), [120, 30, 50])
        XCTAssertEqual(SpanWaterfallMath.runStartMs(for: spans), 0)
        XCTAssertEqual(SpanWaterfallMath.totalDurationMs(for: spans), 120)
    }

    func testUserTimingSpansSurfaceKindAndEvents() throws {
        let spans = try JSONDecoder().decode([SpanSummary].self, from: Data(userTimingFixture.utf8))

        XCTAssertEqual(spans.count, 1)
        let span = try XCTUnwrap(spans.first)

        XCTAssertTrue(span.isUserTiming, "harn.kind=user_timing must drive the isUserTiming flag")
        XCTAssertEqual(span.harnKind, "user_timing")
        XCTAssertEqual(span.events.count, 2, "timing_event sub-phase markers must decode")
        XCTAssertEqual(span.events.map(\.name), ["llm.reflection.start", "llm.reflection.end"])
        XCTAssertEqual(span.events.map(\.offsetMs), [1, 15])
        XCTAssertEqual(span.events.last?.attributes["ok"]?.boolValue, true)
    }

    func testSpanWithoutEventsDecodesEmptyArray() throws {
        let spans = try JSONDecoder().decode([SpanSummary].self, from: Data(threeSpanFixture.utf8))
        XCTAssertTrue(spans.allSatisfy { $0.events.isEmpty })
        XCTAssertFalse(spans.contains { $0.isUserTiming })
    }

    func testTypedHarnSpanFieldsOverrideContradictoryMetadata() {
        var span = HarnRunTraceSpanRecord()
        span.spanId = 7
        span.parentSpanId = 3
        span.kind = "llm_call"
        span.name = "draft"
        span.durationMs = 25
        span.metadata = [
            "result.duration_ms": .int(999),
            "harn.kind": .string("wrong"),
            "harn.span_id": .string("wrong"),
            "harn.parent_span_id": .string("wrong"),
            "cost_usd": .int(99)
        ]
        span.costUsd = 0.002
        let summary = SpanSummary(span)

        XCTAssertEqual(summary.attributes["result.duration_ms"]?.doubleValue, 25)
        XCTAssertEqual(summary.attributes["harn.kind"]?.stringValue, "llm_call")
        XCTAssertEqual(summary.attributes["harn.span_id"]?.stringValue, "7")
        XCTAssertEqual(summary.attributes["harn.parent_span_id"]?.stringValue, "3")
        XCTAssertEqual(summary.attributes["cost_usd"]?.doubleValue, 0.002)
    }

    func testBarWidthMathRoundsToWholePixels() {
        let span = SpanSummary(
            spanID: "span_1",
            parentSpanID: nil,
            name: "dispatch",
            startMs: 10,
            endMs: 40,
            status: "ok",
            attributes: [:]
        )

        let width = SpanWaterfallMath.barWidth(
            for: span,
            runStartMs: 0,
            totalDurationMs: 90,
            availableWidth: 101
        )
        let offset = SpanWaterfallMath.barOffset(
            for: span,
            runStartMs: 0,
            totalDurationMs: 90,
            availableWidth: 101
        )

        XCTAssertEqual(width, 34)
        XCTAssertEqual(offset, 11)
        XCTAssertEqual(width, width.rounded())
        XCTAssertEqual(offset, offset.rounded())
    }

    /// Matches the waterfall projection of Harn's public run-view evidence for
    /// `std/timing` segments, including `timing_event(...)` markers.
    private let userTimingFixture = """
    [
      {
        "span_id": "user_timing_1",
        "parent_span_id": "root",
        "name": "burin.reflection.write_run_reflection",
        "start_ms": 100,
        "end_ms": 130,
        "status": "ok",
        "attributes": {
          "result.status": "ok",
          "result.duration_ms": 30,
          "harn.kind": "user_timing",
          "workflow": "code-mode"
        },
        "events": [
          {"name": "llm.reflection.start", "offset_ms": 1, "attributes": {}},
          {"name": "llm.reflection.end", "offset_ms": 15, "attributes": {"ok": true}}
        ]
      }
    ]
    """

    private let threeSpanFixture = """
    [
      {
        "span_id": "root",
        "parent_span_id": null,
        "name": "ingest",
        "start_ms": 0,
        "end_ms": 120,
        "status": "ok",
        "attributes": {
          "result.status": "ok",
          "result.duration_ms": 120,
          "harn.kind": "pipeline"
        }
      },
      {
        "span_id": "child_dispatch",
        "parent_span_id": "root",
        "name": "dispatch",
        "start_ms": 10,
        "end_ms": 40,
        "status": "ok",
        "attributes": {
          "result.status": "ok",
          "result.duration_ms": 30,
          "harn.kind": "dispatch"
        }
      },
      {
        "span_id": "child_handler",
        "parent_span_id": "root",
        "name": "handler",
        "start_ms": 50,
        "end_ms": 100,
        "status": "error",
        "attributes": {
          "result.status": "error",
          "result.duration_ms": 50,
          "llm.model": "gpt-5.4"
        }
      }
    ]
    """
}
