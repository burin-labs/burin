//
//  ChannelReceiptsTests.swift
//  BurinAppTests
//
//  Codable round-trip + JSON wire-shape pin for `ChannelEmitReceipt` /
//  `ChannelMatchReceipt`. Both sides must agree byte-for-byte with the
//  Rust `harn-vm/src/channels.rs::ChannelEmitReceipt` /
//  `ChannelMatchReceipt` serde output — the harn-vm side is the source
//  of truth, this Swift side just decodes what it produces (#962).
//

@testable import BurinCore
import XCTest

final class ChannelReceiptsTests: XCTestCase {
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
    private let decoder = JSONDecoder()

    // MARK: - Emit receipt

    func testChannelEmitReceiptRoundTripsThroughCodable() throws {
        let receipt = ChannelEmitReceipt(
            eventId: "evt_a1",
            nameResolved: "pr.merged",
            scope: "tenant",
            scopeId: "tenant_42",
            payloadHash: "sha256:abc",
            payload: .object([
                "repo": .string("harn"),
                "pr_number": .int(1812)
            ]),
            emittedAt: ChannelSignedTimestamp(
                value: "2026-05-21T11:00:00Z",
                signature: "sig_xyz",
                keyId: "kid_1"
            ),
            emittedBy: "research-agent",
            pipelineId: "pipe_99",
            sessionId: "sess_abc",
            tenantId: nil,
            topic: "pr.merged",
            inserted: true,
            spanId: 7777
        )
        let data = try encoder.encode(receipt)
        let decoded = try decoder.decode(ChannelEmitReceipt.self, from: data)
        XCTAssertEqual(decoded, receipt)
    }

    func testChannelEmitReceiptUsesSnakeCaseWireKeys() throws {
        let receipt = ChannelEmitReceipt(
            eventId: "evt_b1",
            nameResolved: "pr.merged",
            scope: "tenant",
            scopeId: "tenant_42",
            payloadHash: "sha256:abc",
            payload: .null,
            emittedAt: ChannelSignedTimestamp(value: "2026-05-21T11:00:00Z"),
            emittedBy: "research-agent",
            topic: "pr.merged",
            inserted: true
        )
        let data = try encoder.encode(receipt)
        let json = String(bytes: data, encoding: .utf8) ?? ""
        XCTAssertTrue(json.contains("\"event_id\""), "event_id wire key")
        XCTAssertTrue(json.contains("\"name_resolved\""), "name_resolved wire key")
        XCTAssertTrue(json.contains("\"scope_id\""), "scope_id wire key")
        XCTAssertTrue(json.contains("\"payload_hash\""), "payload_hash wire key")
        XCTAssertTrue(json.contains("\"emitted_at\""), "emitted_at wire key")
        XCTAssertTrue(json.contains("\"emitted_by\""), "emitted_by wire key")
    }

    // MARK: - Match receipt

    func testChannelMatchReceiptRoundTripsThroughCodable() throws {
        let receipt = ChannelMatchReceipt(
            eventId: "evt_a1",
            triggerId: "trig_1",
            bindingKey: "release-watcher",
            nameResolved: "pr.merged",
            scope: "tenant",
            scopeId: "tenant_42",
            matchedAt: ChannelSignedTimestamp(value: "2026-05-21T11:00:01Z"),
            matchedInSessionId: "sess_xyz",
            batch: ChannelMatchBatchInfo(
                batchKey: "release-batch-1",
                size: 3,
                windowMs: 2_820_000,
                constituentEventIds: ["evt_a1", "evt_a2", "evt_a3"]
            ),
            handlerKind: "ReminderInject",
            handlerResult: ChannelMatchResultSummary(kind: "ok", detail: nil),
            spanId: 8888
        )
        let data = try encoder.encode(receipt)
        let decoded = try decoder.decode(ChannelMatchReceipt.self, from: data)
        XCTAssertEqual(decoded, receipt)
    }

    func testChannelMatchReceiptToleratesAbsentBatch() throws {
        // harn-vm uses `serde skip_serializing_if = Option::is_none` so
        // its wire shape omits the key entirely. The decoder must
        // accept that.
        let missingBatchJson = Data("""
        {
          "event_id": "evt_a1",
          "trigger_id": "trig_1",
          "binding_key": "release-watcher",
          "name_resolved": "pr.merged",
          "scope": "tenant",
          "scope_id": "tenant_42",
          "matched_at": {"value": "2026-05-21T11:00:01Z"},
          "handler_kind": "ReminderInject",
          "handler_result": {"kind": "ok"}
        }
        """.utf8)
        let decoded = try decoder.decode(ChannelMatchReceipt.self, from: missingBatchJson)
        XCTAssertNil(decoded.batch)
        XCTAssertNil(decoded.matchedInSessionId)
        XCTAssertEqual(decoded.handlerResult.kind, "ok")
    }

    // MARK: - Forward-compat tolerances

    func testForwardCompatToleratesUnknownHandlerResultKind() throws {
        let json = Data("""
        {"kind": "newkind", "detail": "experimental"}
        """.utf8)
        let decoded = try decoder.decode(ChannelMatchResultSummary.self, from: json)
        XCTAssertEqual(decoded.kind, "newkind")
        XCTAssertEqual(decoded.detail, "experimental")
    }
}
