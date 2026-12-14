//
//  LibrarianHarnFactsLaneTests.swift
//  BurinAppTests
//
//  LibrarianStore conformance for the App-side harn_facts lane.
//

import Foundation
import XCTest
import BurinCore
@testable import BurinApp

final class LibrarianHarnFactsLaneTests: XCTestCase {

    func testHarnFactsLaneReturnsConvertedProbeFacts() async throws {
        let root = try makeWorkspace()
        let ledger = root.appendingPathComponent(".harn/memory/project/facts/events.jsonl")
        try FileManager.default.createDirectory(
            at: ledger.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try """
        {"type":"store","id":"probe_fact","value":{"schema":"harn.fact.v1","id":"probe_fact","claim":"typecheck pass","confidence":0.9,"evidence":[{"kind":"tool_output","ref":"probe_42","snippet":"ok"}],"provenance":{"source":"probe","probe_kind":"typecheck","command":"harn check --json"}},"stored_at":"2026-05-25T01:43:44.284903+00:00"}
        """.write(to: ledger, atomically: true, encoding: .utf8)

        let registry = LibrarianRegistry()
        await registry.register(HarnProbeFactLane())

        let results = await registry.query(
            LibrarianQuery(lane: .harnFacts, projectRoot: root.path)
        )

        XCTAssertEqual(results.count, 1)
        guard case let .harnFact(fact) = results[0] else {
            return XCTFail("expected harn fact, got \(results[0])")
        }
        XCTAssertEqual(fact.id, "probe_fact")
        XCTAssertEqual(fact.probeKind, "typecheck")
        XCTAssertEqual(fact.command, "harn check --json")
        XCTAssertEqual(fact.confidence, 0.9)
        XCTAssertEqual(fact.evidence.first?.ref, "probe_42")
    }

    func testHarnFactsLaneFiltersByMinConfidenceAndSince() async throws {
        let root = try makeWorkspace()
        let ledger = root.appendingPathComponent(".harn/memory/project/facts/events.jsonl")
        try FileManager.default.createDirectory(
            at: ledger.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try [
            """
            {"type":"store","id":"old_low","value":{"schema":"harn.fact.v1","id":"old_low","claim":"low fact","confidence":0.2,"evidence":[],"provenance":{"source":"probe","probe_kind":"typecheck"}},"stored_at":"2026-04-01T00:00:00+00:00"}
            """,
            """
            {"type":"store","id":"recent_high","value":{"schema":"harn.fact.v1","id":"recent_high","claim":"high fact","confidence":0.95,"evidence":[],"provenance":{"source":"probe","probe_kind":"lint"}},"stored_at":"2026-05-20T00:00:00+00:00"}
            """
        ].joined(separator: "\n").write(to: ledger, atomically: true, encoding: .utf8)

        let registry = LibrarianRegistry()
        await registry.register(HarnProbeFactLane())

        let since = try XCTUnwrap(
            Calendar.current.date(from: DateComponents(timeZone: TimeZone(secondsFromGMT: 0), year: 2026, month: 5, day: 1))
        )
        let filtered = await registry.query(
            LibrarianQuery(
                lane: .harnFacts,
                projectRoot: root.path,
                filter: LibrarianFilter(minConfidence: 0.8, since: since)
            )
        )

        XCTAssertEqual(filtered.count, 1)
        if case let .harnFact(fact) = filtered[0] {
            XCTAssertEqual(fact.id, "recent_high")
        }
    }

    func testHarnFactsLaneFiltersBeforeApplyingLimit() async throws {
        let root = try makeWorkspace()
        let ledger = root.appendingPathComponent(".harn/memory/project/facts/events.jsonl")
        try FileManager.default.createDirectory(
            at: ledger.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try [
            """
            {"type":"store","id":"new_low","value":{"schema":"harn.fact.v1","id":"new_low","claim":"new low","confidence":0.1,"evidence":[],"provenance":{"source":"probe","probe_kind":"lint"}},"stored_at":"2026-05-20T00:00:00+00:00"}
            """,
            """
            {"type":"store","id":"old_high","value":{"schema":"harn.fact.v1","id":"old_high","claim":"old high","confidence":0.95,"evidence":[],"provenance":{"source":"probe","probe_kind":"typecheck"}},"stored_at":"2026-04-01T00:00:00+00:00"}
            """
        ].joined(separator: "\n").write(to: ledger, atomically: true, encoding: .utf8)

        let registry = LibrarianRegistry()
        await registry.register(HarnProbeFactLane())

        let filtered = await registry.query(
            LibrarianQuery(
                lane: .harnFacts,
                projectRoot: root.path,
                limit: 1,
                filter: LibrarianFilter(minConfidence: 0.8)
            )
        )

        XCTAssertEqual(filtered.count, 1)
        if case let .harnFact(fact) = filtered[0] {
            XCTAssertEqual(fact.id, "old_high")
        } else {
            XCTFail("expected harn fact, got \(filtered[0])")
        }
    }

    func testHarnFactsLaneFreshnessReturnsNewestStoredAt() async throws {
        let root = try makeWorkspace()
        let ledger = root.appendingPathComponent(".harn/memory/project/facts/events.jsonl")
        try FileManager.default.createDirectory(
            at: ledger.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try [
            """
            {"type":"store","id":"a","value":{"schema":"harn.fact.v1","id":"a","claim":"fact a","confidence":0.5,"evidence":[],"provenance":{"source":"probe"}},"stored_at":"2026-04-01T00:00:00+00:00"}
            """,
            """
            {"type":"store","id":"b","value":{"schema":"harn.fact.v1","id":"b","claim":"fact b","confidence":0.6,"evidence":[],"provenance":{"source":"probe"}},"stored_at":"2026-05-20T00:00:00+00:00"}
            """
        ].joined(separator: "\n").write(to: ledger, atomically: true, encoding: .utf8)

        let lane = HarnProbeFactLane()
        let freshness = lane.freshness(for: root.path)
        let expected = try XCTUnwrap(
            Calendar.current.date(from: DateComponents(timeZone: TimeZone(secondsFromGMT: 0), year: 2026, month: 5, day: 20))
        )
        XCTAssertEqual(freshness, expected)
    }

    func testHarnFactsLaneEmptyProjectReturnsEmpty() async {
        let registry = LibrarianRegistry()
        await registry.register(HarnProbeFactLane())

        let empty = await registry.query(
            LibrarianQuery(lane: .harnFacts, projectRoot: "")
        )
        XCTAssertTrue(empty.isEmpty)
    }

    private func makeWorkspace() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-librarian-harn-facts-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
}
