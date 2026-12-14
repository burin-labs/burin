//
//  ArtifactEntryTests.swift
//  BurinCoreTests
//
//  Verifies the agent-emitted artifact pipeline:
//
//  - The generated session-update decoder admits artifact payloads, which
//    `ArtifactEntry` projects without rereading the envelope.
//  - `TranscriptACPRouter` dispatches `sessionUpdate == "artifact"` into a
//    `.upsertArtifact` store mutation and returns the typed entry.
//  - Unknown / vega-lite kinds preserve the degraded `fallback` so a
//    renderer never silently drops them.
//  - Re-emitting an `artifactId` upserts in place rather than stacking.
//

import XCTest
@testable import BurinCore

final class ArtifactEntryTests: XCTestCase {

    private func makeRouter() -> (TranscriptACPRouter, TranscriptStore) {
        let store = TranscriptStore()
        return (TranscriptACPRouter(store: store), store)
    }

    /// Build a flat `artifact` envelope with all payload fields nested
    /// under `_meta.harn`, matching the harn wire contract.
    private func artifactEnvelope(
        artifactId: String = "art-1",
        kind: String = "mermaid",
        title: String? = "My Diagram",
        mimeType: String? = "text/vnd.mermaid",
        spec: ACPValue = .object(["code": .string("graph TD; A-->B")]),
        fallback: String = "A -> B (mermaid)",
        sizeBytes: Int? = 42
    ) -> [String: ACPValue] {
        var harn: [String: ACPValue] = [
            "artifactId": .string(artifactId),
            "kind": .string(kind),
            "spec": spec,
            "fallback": .string(fallback),
            "provenance": .object(["tool": .string("emit_chart")]),
            "metadata": .object(["turn": .int(3)])
        ]
        harn["title"] = title.map(ACPValue.string) ?? .null
        if let mimeType { harn["mimeType"] = .string(mimeType) }
        if let sizeBytes { harn["sizeBytes"] = .int(sizeBytes) }
        return [
            "sessionUpdate": .string("artifact"),
            "_meta": .object(["harn": .object(harn)])
        ]
    }

    // MARK: - Decoding

    private func decodeArtifact(_ envelope: [String: ACPValue]) -> ArtifactEntry? {
        guard case .typed(.artifact(let update)) = HarnSessionUpdatePayload.decode(
            envelope["update"]?.objectValue ?? envelope
        ) else { return nil }
        return ArtifactEntry(payload: update.meta.harn)
    }

    func testDecodesAllFieldsFromHarnMeta() {
        guard let artifact = decodeArtifact(artifactEnvelope()) else {
            return XCTFail("expected a decoded artifact")
        }
        XCTAssertEqual(artifact.artifactId, "art-1")
        XCTAssertEqual(artifact.kind, .mermaid)
        XCTAssertEqual(artifact.title, "My Diagram")
        XCTAssertEqual(artifact.mimeType, "text/vnd.mermaid")
        XCTAssertEqual(artifact.fallback, "A -> B (mermaid)")
        XCTAssertEqual(artifact.sizeBytes, 42)
        XCTAssertEqual(artifact.mermaidCode, "graph TD; A-->B")
        XCTAssertNotNil(artifact.provenance)
        XCTAssertNotNil(artifact.metadata)
    }

    func testDecodesFromNestedUpdateShape() {
        // Some surfaces forward `{ update: { sessionUpdate, _meta } }`
        // without merging; the decoder must probe the nested object too.
        let inner = artifactEnvelope()
        let nested: [String: ACPValue] = [
            "sessionId": .string("s1"),
            "update": .object(inner)
        ]
        guard let artifact = decodeArtifact(nested) else {
            return XCTFail("expected a decoded artifact from nested shape")
        }
        XCTAssertEqual(artifact.artifactId, "art-1")
        XCTAssertEqual(artifact.kind, .mermaid)
    }

    func testMissingArtifactIdReturnsNil() {
        var env = artifactEnvelope()
        // Strip artifactId from the harn meta.
        env["_meta"] = .object(["harn": .object([
            "kind": .string("mermaid"),
            "fallback": .string("x")
        ])])
        XCTAssertNil(decodeArtifact(env))
    }

    func testNoHarnMetaReturnsNil() {
        // Fields incorrectly placed at the root (not under _meta.harn)
        // must not decode — a harn test enforces they live under _meta.
        let env: [String: ACPValue] = [
            "sessionUpdate": .string("artifact"),
            "artifactId": .string("leaked"),
            "kind": .string("mermaid")
        ]
        XCTAssertNil(decodeArtifact(env))
    }

    func testUnknownKindPreservesFallback() {
        let env = artifactEnvelope(kind: "sankey", fallback: "(degraded sankey)")
        guard let artifact = decodeArtifact(env) else {
            return XCTFail("unknown kind should still decode")
        }
        XCTAssertEqual(artifact.kind, .unknown("sankey"))
        XCTAssertEqual(artifact.fallback, "(degraded sankey)")
        XCTAssertNil(artifact.mermaidCode)
    }

    func testMissingMimeTypeFallsBackToKindDefault() {
        let env = artifactEnvelope(kind: "table", mimeType: nil)
        let artifact = decodeArtifact(env)
        XCTAssertEqual(artifact?.mimeType, "application/vnd.harn.table+json")
    }

    // MARK: - Router dispatch

    func testRouterUpsertsArtifactIntoStore() {
        let (router, store) = makeRouter()
        let routed = router.routeTypedFixture(updateType: "artifact", envelope: artifactEnvelope())

        guard case .artifact(let entry)? = routed else {
            return XCTFail("router should return the artifact entry")
        }
        XCTAssertEqual(entry.artifactId, "art-1")

        guard case .artifact(let stored)? = store.entries.first else {
            return XCTFail("store should hold the upserted artifact")
        }
        XCTAssertEqual(stored.kind, .mermaid)
        XCTAssertEqual(store.count, 1)
    }

    func testReEmittedArtifactUpsertsInPlace() {
        let (router, store) = makeRouter()
        router.routeTypedFixture(updateType: "artifact", envelope: artifactEnvelope(fallback: "v1"))
        router.routeTypedFixture(updateType: "artifact", envelope: artifactEnvelope(fallback: "v2"))

        XCTAssertEqual(store.count, 1, "same artifactId should replace, not stack")
        guard case .artifact(let stored)? = store.entries.first else {
            return XCTFail("expected one artifact")
        }
        XCTAssertEqual(stored.fallback, "v2")
    }

    func testUndecodableArtifactIsRefusedBeforeProjection() {
        guard case .refused = HarnSessionUpdatePayload.decode(["sessionUpdate": .string("artifact")]) else {
            return XCTFail("a missing artifact payload must be refused")
        }
    }

    func testTableSpecCarriesThroughRouter() {
        let (router, _) = makeRouter()
        let tableSpec: ACPValue = .object([
            "columns": .array([.string("Name"), .string("Count")]),
            "rows": .array([
                .array([.string("foo"), .int(3)]),
                .array([.string("bar"), .int(7)])
            ])
        ])
        let env = artifactEnvelope(
            kind: "table",
            mimeType: "application/vnd.harn.table+json",
            spec: tableSpec,
            fallback: "Name | Count\nfoo | 3\nbar | 7"
        )
        guard case .artifact(let entry)? = router.routeTypedFixture(updateType: "artifact", envelope: env) else {
            return XCTFail("expected a table artifact")
        }
        XCTAssertEqual(entry.kind, .table)
        XCTAssertEqual(entry.spec["rows"]?.arrayValue?.count, 2)
    }
}
