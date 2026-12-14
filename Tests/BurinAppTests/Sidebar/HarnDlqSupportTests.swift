//
//  HarnDlqSupportTests.swift
//  BurinAppTests
//
//  Coverage for the DLQ classifier (mirrored from harn-vm), the filter
//  predicate, the rate-spike detector, and the conformance fixture
//  formatter.
//

import XCTest
@testable import BurinApp

final class HarnDlqSupportTests: XCTestCase {
    // MARK: classifier

    func testClassifierMatchesHarnVmFixtures() {
        // Mirrors `classify_trigger_dlq_error_maps_operational_classes` in
        // harn-vm/src/triggers/topics.rs. If this test starts failing after a
        // bundled-Harn bump, sync the Swift impl.
        XCTAssertEqual(
            HarnDlqErrorClassifier.classify("provider returned 503 service unavailable"),
            "provider_5xx"
        )
        XCTAssertEqual(
            HarnDlqErrorClassifier.classify("predicate VmError::Thrown: nope"),
            "predicate_panic"
        )
        XCTAssertEqual(
            HarnDlqErrorClassifier.classify("handler timed out after wall-clock deadline"),
            "handler_timeout"
        )
        XCTAssertEqual(
            HarnDlqErrorClassifier.classify("downstream auth failed with 401"),
            "auth_failed"
        )
        XCTAssertEqual(
            HarnDlqErrorClassifier.classify("trigger budget exhausted"),
            "budget_exhausted"
        )
        XCTAssertEqual(HarnDlqErrorClassifier.classify("boom"), "unknown")
    }

    func testDisplayLabelsRenderHumanReadableForKnownClasses() {
        XCTAssertEqual(HarnDlqErrorClassifier.displayLabel(for: "provider_5xx"), "Provider 5xx")
        XCTAssertEqual(HarnDlqErrorClassifier.displayLabel(for: "handler_timeout"), "Handler timeout")
        XCTAssertEqual(HarnDlqErrorClassifier.displayLabel(for: "unknown"), "Unknown")
        // Unknown-to-this-implementation classes still render readably.
        XCTAssertEqual(HarnDlqErrorClassifier.displayLabel(for: "weird_new_class"), "Weird New Class")
    }

    // MARK: filter

    func testFilterMatchesEverythingByDefault() {
        let entry = makeEntry(triggerId: "alpha", errorClass: "handler_timeout")
        XCTAssertTrue(HarnDlqFilter.initial.matches(entry))
        XCTAssertFalse(HarnDlqFilter.initial.isActive)
    }

    func testFilterScopesByTriggerProviderAndClass() {
        let alphaTimeout = makeEntry(triggerId: "alpha", provider: "github", errorClass: "handler_timeout")
        let alphaBudget = makeEntry(triggerId: "alpha", provider: "github", errorClass: "budget_exhausted")
        let betaTimeout = makeEntry(triggerId: "beta", provider: "linear", errorClass: "handler_timeout")

        var filter = HarnDlqFilter.initial
        filter.trigger = "alpha"
        XCTAssertEqual(filter.apply(to: [alphaTimeout, alphaBudget, betaTimeout]).count, 2)

        filter.errorClass = "handler_timeout"
        XCTAssertEqual(filter.apply(to: [alphaTimeout, alphaBudget, betaTimeout]).map(\.eventId), [alphaTimeout.eventId])

        filter.provider = "linear"
        XCTAssertTrue(filter.apply(to: [alphaTimeout, alphaBudget, betaTimeout]).isEmpty)
    }

    func testFilterTimeWindowDropsEntriesOlderThanCutoff() {
        let now = Date(timeIntervalSince1970: 1_715_000_000)
        let recent = makeEntry(receivedAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(-60)))
        let old = makeEntry(receivedAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(-3600 * 48)))

        var filter = HarnDlqFilter.initial
        filter.timeWindow = .lastDay
        let result = filter.apply(to: [recent, old], now: now)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.eventId, recent.eventId)
    }

    // MARK: spike detector

    func testSpikeDetectorReturnsNilBelowThreshold() {
        let now = Date(timeIntervalSince1970: 1_715_000_000)
        let detector = HarnDlqSpikeDetector(windowSeconds: 60, entryThreshold: 5)
        let entries = (0..<3).map { idx in
            makeEntry(eventId: "e\(idx)", receivedAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(-Double(idx * 10))))
        }
        XCTAssertNil(detector.evaluate(entries: entries, now: now))
    }

    func testSpikeDetectorEmitsAlertWhenThresholdMet() {
        let now = Date(timeIntervalSince1970: 1_715_000_000)
        let detector = HarnDlqSpikeDetector(windowSeconds: 60, entryThreshold: 3)
        let entries = (0..<4).map { idx in
            makeEntry(
                eventId: "e\(idx)",
                triggerId: "alpha",
                receivedAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(-Double(idx * 5)))
            )
        }
        let alert = detector.evaluate(entries: entries, now: now)
        XCTAssertNotNil(alert)
        XCTAssertEqual(alert?.entriesInWindow, 4)
        XCTAssertEqual(alert?.triggerId, "alpha")
    }

    func testSpikeDetectorOmitsTriggerIdWhenSpikeIsCrossTrigger() {
        let now = Date(timeIntervalSince1970: 1_715_000_000)
        let detector = HarnDlqSpikeDetector(windowSeconds: 60, entryThreshold: 3)
        let entries: [HarnDlqEntry] = [
            makeEntry(eventId: "e1", triggerId: "alpha", receivedAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(-5))),
            makeEntry(eventId: "e2", triggerId: "alpha", receivedAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(-10))),
            makeEntry(eventId: "e3", triggerId: "beta", receivedAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(-15))),
            makeEntry(eventId: "e4", triggerId: "gamma", receivedAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(-20)))
        ]
        let alert = detector.evaluate(entries: entries, now: now)
        XCTAssertEqual(alert?.entriesInWindow, 4)
        XCTAssertNil(alert?.triggerId)
    }

    // MARK: fixture formatter

    func testFixtureFormatterIncludesPayloadAndErrorClass() {
        let entry = makeEntry(
            id: "dlq_99",
            eventId: "evt_99",
            triggerId: "github-new-issue",
            errorClass: "provider_5xx"
        )
        let rendered = HarnDlqFixtureFormatter.render(entry: entry)
        XCTAssertTrue(rendered.contains("trigger_id = \"github-new-issue\""))
        XCTAssertTrue(rendered.contains("event_id = \"evt_99\""))
        XCTAssertTrue(rendered.contains("error_class = \"provider_5xx\""))
        XCTAssertTrue(rendered.contains("event = <<EVENT"))
        XCTAssertTrue(rendered.contains("provider_payload = <<PAYLOAD"))
    }

    func testFixtureFormatterEscapesQuotesAndBackslashes() {
        let entry = makeEntry(error: #"500: weird "thing" \n trailing"#)
        let rendered = HarnDlqFixtureFormatter.render(entry: entry)
        XCTAssertTrue(rendered.contains(#"expected_error = "500: weird \"thing\" \\n trailing""#))
    }

    // MARK: helpers

    private func makeEntry(
        id: String = "dlq_1",
        eventId: String = "evt_1",
        triggerId: String = "alpha",
        provider: String = "github",
        kind: String = "github.issue",
        error: String = "boom",
        errorClass: String = "unknown",
        receivedAt: String? = "2026-04-19T20:00:00Z"
    ) -> HarnDlqEntry {
        HarnDlqEntry(
            id: id,
            eventId: eventId,
            triggerId: triggerId,
            provider: provider,
            kind: kind,
            state: "pending",
            error: error,
            errorClass: errorClass,
            receivedAt: receivedAt,
            attemptCount: 1,
            payloadPretty: "{\n  \"task_id\": \"123\"\n}",
            eventPretty: "{\n  \"id\": \"evt_1\"\n}",
            retryHistory: [],
            rawJSON: "{}"
        )
    }
}
