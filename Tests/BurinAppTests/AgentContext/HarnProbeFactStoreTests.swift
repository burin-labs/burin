import Foundation
import XCTest
@testable import BurinApp

final class HarnProbeFactStoreTests: XCTestCase {
    func testListRecentProbeFactsReturnsOnlyProbeFacts() throws {
        let root = try makeWorkspace()
        let ledger = root.appendingPathComponent(".harn/memory/project/facts/events.jsonl")
        try FileManager.default.createDirectory(
            at: ledger.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try [
            """
            {"type":"store","id":"manual_fact","value":{"schema":"harn.fact.v1","id":"manual_fact","claim":"manual fact","confidence":0.5,"evidence":[],"provenance":{"source":"manual"}},"stored_at":"2026-05-25T01:42:00+00:00"}
            """,
            """
            {"type":"store","id":"probe_fact","value":{"schema":"harn.fact.v1","id":"probe_fact","claim":"probe typecheck `let x = 1` -> pass","confidence":0.9,"evidence":[{"kind":"tool_output","ref":"probe_123","snippet":"typecheck outcome=pass errors=0 warnings=1"}],"provenance":{"source":"probe","probe_kind":"typecheck","command":"harn check <snippet> --json"}},"stored_at":"2026-05-25T01:43:44.284903+00:00"}
            """
        ].joined(separator: "\n").write(to: ledger, atomically: true, encoding: .utf8)

        let facts = HarnProbeFactStore().listRecentProbeFacts(projectRoot: root.path)

        XCTAssertEqual(facts.map(\.id), ["probe_fact"])
        XCTAssertEqual(facts.first?.probeKind, "typecheck")
        XCTAssertEqual(facts.first?.command, "harn check <snippet> --json")
        XCTAssertEqual(facts.first?.evidence.first?.ref, "probe_123")
    }

    private func makeWorkspace() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-probe-facts-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
}
