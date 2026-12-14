//
//  TranscriptACPRouterTests+Channel.swift
//  BurinCoreTests
//
//  Channel emit / match / drain decision tests (B-07, B-08)
//  for TranscriptACPRouter.
//

import XCTest
@testable import BurinCore

extension TranscriptACPRouterTests {

    // MARK: - Channel emit / match / drain decision (B-07, B-08)

    func testChannelEmitReceiptAppendsTranscriptEntry() {
        let (router, store) = makeRouter()
        router.route(
            updateType: "channel_emit_receipt",
            envelope: channelEmitEnvelope(
                eventId: "evt-1",
                name: "pr.merged",
                emittedBy: "research-agent"
            )
        )

        let emit: ChannelEmitEntry? = store.entries.compactMap {
            if case .channelEmit(let entry) = $0 { return entry } else { return nil }
        }.first
        XCTAssertEqual(emit?.eventId, "evt-1")
        XCTAssertEqual(emit?.nameResolved, "pr.merged")
        XCTAssertEqual(emit?.emittedBy, "research-agent")
    }

    func testChannelEmitReceiptDedupesByEventId() {
        let (router, store) = makeRouter()
        for _ in 0..<2 {
            router.route(
                updateType: "channel_emit_receipt",
                envelope: channelEmitEnvelope(eventId: "evt-dup", name: "ci.done")
            )
        }
        let count = store.entries.filter {
            if case .channelEmit = $0 { return true } else { return false }
        }.count
        XCTAssertEqual(count, 1, "duplicate event_id should not fan out")
    }

    func testChannelMatchReceiptAppendsTranscriptEntry() {
        let (router, store) = makeRouter()
        router.route(
            updateType: "channel_match_receipt",
            envelope: channelMatchEnvelope(
                eventId: "evt-1",
                triggerId: "release-watcher",
                bindingKey: "bk-1",
                name: "pr.merged"
            )
        )
        let match: ChannelMatchEntry? = store.entries.compactMap {
            if case .channelMatch(let entry) = $0 { return entry } else { return nil }
        }.first
        XCTAssertEqual(match?.triggerId, "release-watcher")
        XCTAssertEqual(match?.bindingKey, "bk-1")
    }

    func testDrainDecisionRoutesAndDedupes() {
        let (router, store) = makeRouter()
        for _ in 0..<2 {
            router.route(updateType: "drain_decision", envelope: drainDecisionEnvelope(
                pipelineId: "pipeline-abc",
                itemId: "wkr-123",
                action: "resume",
                turn: 4
            ))
        }
        let decisions: [DrainDecisionEntry] = store.entries.compactMap {
            if case .drainDecision(let entry) = $0 { return entry } else { return nil }
        }
        XCTAssertEqual(decisions.count, 1)
        XCTAssertEqual(decisions.first?.action, .resume)
        XCTAssertEqual(decisions.first?.itemId, "wkr-123")
        XCTAssertEqual(decisions.first?.signedAtISO, "2026-05-22T17:00:00Z")
        XCTAssertEqual(decisions.first?.signatureVerified, true)
        XCTAssertEqual(decisions.first?.auditEventId, "audit-1")
    }

    // MARK: - Channel / drain envelope builders

    func channelEmitEnvelope(
        eventId: String,
        name: String,
        scope: String = "pipeline",
        scopeId: String = "scope-1",
        emittedBy: String = "agent",
        emittedAt: String = "2026-05-22T17:00:00Z"
    ) -> [String: ACPValue] {
        [
            "_meta": .object([
                "harn": .object([
                    "receipt": .object([
                        "event_id": .string(eventId),
                        "name_resolved": .string(name),
                        "scope": .string(scope),
                        "scope_id": .string(scopeId),
                        "payload_hash": .string("sha256:abc"),
                        "payload": .object(["repo": .string("harn")]),
                        "emitted_at": .object(["value": .string(emittedAt)]),
                        "emitted_by": .string(emittedBy),
                        "topic": .string(name),
                        "inserted": .bool(true)
                    ])
                ])
            ])
        ]
    }

    func channelMatchEnvelope(
        eventId: String,
        triggerId: String,
        bindingKey: String,
        name: String,
        scope: String = "pipeline",
        scopeId: String = "scope-1",
        matchedAt: String = "2026-05-22T17:00:01Z"
    ) -> [String: ACPValue] {
        [
            "_meta": .object([
                "harn": .object([
                    "receipt": .object([
                        "event_id": .string(eventId),
                        "trigger_id": .string(triggerId),
                        "binding_key": .string(bindingKey),
                        "name_resolved": .string(name),
                        "scope": .string(scope),
                        "scope_id": .string(scopeId),
                        "matched_at": .object(["value": .string(matchedAt)]),
                        "handler_kind": .string("ReminderInject"),
                        "handler_result": .object(["kind": .string("delivered")])
                    ])
                ])
            ])
        ]
    }

    func drainDecisionEnvelope(
        pipelineId: String,
        itemId: String,
        action: String,
        turn: Int
    ) -> [String: ACPValue] {
        [
            "_meta": .object([
                "harn": .object([
                    "decision": .object([
                        "pipeline_id": .string(pipelineId),
                        "item": .object([
                            "category": .string("suspended_subagent"),
                            "id": .string(itemId),
                            "summary": .string("investigate-callers")
                        ]),
                        "action": .string(action),
                        "reason": .string("Original review is complete."),
                        "decided_at_turn": .int(turn),
                        "settlement_agent_session_id": .string("drain-1"),
                        "signed_at": .object([
                            "value": .string("2026-05-22T17:00:00Z"),
                            "signature": .string("sig-1"),
                            "key_id": .string("key-1"),
                            "signature_verified": .bool(true)
                        ]),
                        "audit_event_id": .string("audit-1")
                    ])
                ])
            ])
        ]
    }
}
