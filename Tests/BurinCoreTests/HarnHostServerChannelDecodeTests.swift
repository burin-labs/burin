import XCTest
@testable import BurinCore

/// Verifies ACP `session/update` arms for channel emit / match receipts
/// (#962) and drain decision (#960) decode the typed Codable structs
/// and forward them to `AgentDelegate`. The wire shape is still
/// settling upstream (CH-06 / settlement-agent epic) so the decoders
/// are written to accept the receipt at the envelope root, under
/// `receipt` / `decision`, under `content`, or under `_meta.harn` —
/// the tests pin both the envelope-root and `_meta.harn`-nested
/// shapes for forward-compat.
final class HarnHostServerChannelDecodeTests: XCTestCase {

    private func makeServer(delegate: AgentDelegate) -> HarnHostServer {
        let projectRoot = NSTemporaryDirectory()
            .appending("harn-channel-decode-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(
            atPath: projectRoot,
            withIntermediateDirectories: true
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(atPath: projectRoot)
        }
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        ctx.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        return HarnHostServer(context: ctx, environment: env, delegate: delegate, pipelineBridge: bridge)
    }

    // MARK: - channel_emit_receipt

    func testChannelEmitReceiptDecodesFromEnvelopeRoot() {
        let recorder = ChannelDecodeRecorder()
        let server = makeServer(delegate: recorder)

        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("channel_emit_receipt"),
            "event_id": .string("evt_001"),
            "name_resolved": .string("workspace.foo"),
            "scope": .string("workspace"),
            "scope_id": .string("ws_a1"),
            "payload_hash": .string("sha256:abc"),
            "payload": .object(["k": .string("v")]),
            "emitted_at": .object([
                "value": .string("2026-05-21T11:00:00Z"),
                "signature": .string("sig"),
                "key_id": .string("key1")
            ]),
            "emitted_by": .string("pipeline.foo"),
            "topic": .string("workspace.foo"),
            "inserted": .bool(true)
        ]))

        XCTAssertEqual(recorder.emits.count, 1)
        XCTAssertEqual(recorder.emits.first?.eventId, "evt_001")
        XCTAssertEqual(recorder.emits.first?.nameResolved, "workspace.foo")
        XCTAssertEqual(recorder.emits.first?.scope, "workspace")
        XCTAssertEqual(recorder.emits.first?.inserted, true)
        XCTAssertEqual(recorder.emits.first?.emittedAt.value, "2026-05-21T11:00:00Z")
        XCTAssertEqual(recorder.emits.first?.emittedAt.keyId, "key1")
    }

    func testChannelEmitReceiptDecodesFromMetaHarnReceiptKey() {
        let recorder = ChannelDecodeRecorder()
        let server = makeServer(delegate: recorder)

        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("channel_emit_receipt"),
            "_meta": .object([
                "harn": .object([
                    "receipt": .object([
                        "event_id": .string("evt_meta"),
                        "name_resolved": .string("session.bar"),
                        "scope": .string("session"),
                        "scope_id": .string("sess_x"),
                        "payload_hash": .string("sha256:meta"),
                        "payload": .object([:]),
                        "emitted_at": .object(["value": .string("2026-05-21T11:00:01Z")]),
                        "emitted_by": .string("pipeline.bar"),
                        "topic": .string("session.bar"),
                        "inserted": .bool(false)
                    ])
                ])
            ])
        ]))

        XCTAssertEqual(recorder.emits.map(\.eventId), ["evt_meta"])
        XCTAssertEqual(recorder.emits.first?.inserted, false)
        XCTAssertNil(recorder.emits.first?.emittedAt.signature)
    }

    func testChannelEmitReceiptAcceptsLatestHarnEmitShape() {
        let recorder = ChannelDecodeRecorder()
        let server = makeServer(delegate: recorder)

        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("channel_emit_receipt"),
            "receipt": .object([
                "id": .string("channel_evt_1"),
                "event_id": .int(1),
                "name": .string("tenant:default:release.ready"),
                "scope": .string("tenant"),
                "scope_id": .string("default"),
                "payload": .object(["repo": .string("harn")]),
                "emitted_at": .object([
                    "at": .string("2026-05-21T11:00:01Z"),
                    "signature": .string("sig"),
                    "key_id": .string("key1")
                ]),
                "emitted_by": .string("task_root"),
                "inserted": .bool(true)
            ])
        ]))

        XCTAssertEqual(recorder.emits.first?.eventId, "channel_evt_1")
        XCTAssertEqual(recorder.emits.first?.nameResolved, "tenant:default:release.ready")
        XCTAssertEqual(recorder.emits.first?.payloadHash, "")
        XCTAssertEqual(recorder.emits.first?.topic, "channels.tenant.default.tenant:default:release.ready")
        XCTAssertEqual(recorder.emits.first?.emittedAt.value, "2026-05-21T11:00:01Z")
    }

    func testChannelEmitReceiptMissingRequiredFieldsIsIgnored() {
        let recorder = ChannelDecodeRecorder()
        let server = makeServer(delegate: recorder)

        // Empty payload — decoder bails, nothing forwarded.
        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("channel_emit_receipt")
        ]))

        XCTAssertTrue(recorder.emits.isEmpty)
    }

    // MARK: - channel_match_receipt

    func testChannelMatchReceiptDecodesFromEnvelopeRoot() {
        let recorder = ChannelDecodeRecorder()
        let server = makeServer(delegate: recorder)

        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("channel_match_receipt"),
            "event_id": .string("evt_001"),
            "trigger_id": .string("trig_a"),
            "binding_key": .string("bind_a"),
            "name_resolved": .string("workspace.foo"),
            "scope": .string("workspace"),
            "scope_id": .string("ws_a1"),
            "matched_at": .object(["value": .string("2026-05-21T11:00:02Z")]),
            "handler_kind": .string("pipeline"),
            "handler_result": .object([
                "kind": .string("ok"),
                "detail": .string("ran cleanly")
            ])
        ]))

        XCTAssertEqual(recorder.matches.count, 1)
        XCTAssertEqual(recorder.matches.first?.eventId, "evt_001")
        XCTAssertEqual(recorder.matches.first?.triggerId, "trig_a")
        XCTAssertEqual(recorder.matches.first?.bindingKey, "bind_a")
        XCTAssertEqual(recorder.matches.first?.handlerKind, "pipeline")
        XCTAssertEqual(recorder.matches.first?.handlerResult.kind, "ok")
        XCTAssertEqual(recorder.matches.first?.handlerResult.detail, "ran cleanly")
    }

    func testChannelMatchReceiptWithBatchInfoDecodes() {
        let recorder = ChannelDecodeRecorder()
        let server = makeServer(delegate: recorder)

        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("channel_match_receipt"),
            "receipt": .object([
                "event_id": .string("evt_batch"),
                "trigger_id": .string("trig_b"),
                "binding_key": .string("bind_b"),
                "name_resolved": .string("workspace.batched"),
                "scope": .string("workspace"),
                "scope_id": .string("ws_a1"),
                "matched_at": .object(["value": .string("2026-05-21T11:00:03Z")]),
                "batch": .object([
                    "batch_key": .string("bk1"),
                    "size": .int(3),
                    "window_ms": .int(500),
                    "constituent_event_ids": .array([
                        .string("e1"), .string("e2"), .string("e3")
                    ])
                ]),
                "handler_kind": .string("pipeline"),
                "handler_result": .object(["kind": .string("ok")])
            ])
        ]))

        XCTAssertEqual(recorder.matches.first?.batch?.size, 3)
        XCTAssertEqual(recorder.matches.first?.batch?.windowMs, 500)
        XCTAssertEqual(recorder.matches.first?.batch?.constituentEventIds, ["e1", "e2", "e3"])
    }

    func testChannelMatchReceiptAcceptsBatchCountAlias() {
        let recorder = ChannelDecodeRecorder()
        let server = makeServer(delegate: recorder)

        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("channel_match_receipt"),
            "receipt": .object([
                "id": .string("channel_evt_1"),
                "event_id": .int(1),
                "trigger_id": .string("trig_b"),
                "binding_key": .string("bind_b"),
                "name_resolved": .string("workspace.batched"),
                "scope": .string("workspace"),
                "scope_id": .string("ws_a1"),
                "matched_at": .object(["at": .string("2026-05-21T11:00:03Z")]),
                "batch": .object([
                    "batch_key": .string("bk1"),
                    "count": .int(2),
                    "constituent_event_ids": .array([
                        .string("e1"), .string("e2")
                    ])
                ]),
                "handler_kind": .string("pipeline"),
                "handler_result": .object(["kind": .string("ok")])
            ])
        ]))

        XCTAssertEqual(recorder.matches.first?.eventId, "channel_evt_1")
        XCTAssertEqual(recorder.matches.first?.batch?.size, 2)
        XCTAssertEqual(recorder.matches.first?.batch?.constituentEventIds, ["e1", "e2"])
    }

    // MARK: - drain_decision

    func testDrainDecisionDecodesFromEnvelopeRoot() {
        let recorder = ChannelDecodeRecorder()
        let server = makeServer(delegate: recorder)

        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("drain_decision"),
            "pipeline_id": .string("settlement.drain"),
            "item": .object([
                "category": .string("suspended_subagent"),
                "id": .string("wkr_a1"),
                "summary": .string("waiting for tool result")
            ]),
            "action": .string("resume"),
            "reason": .string("scheduled drain window"),
            "decided_at_turn": .int(42),
            "settlement_agent_session_id": .string("sess_drain"),
            "signed_at": .object([
                "at": .string("2026-05-22T17:00:00Z"),
                "signature": .string("sig-1"),
                "key_id": .string("key-1"),
                "signature_verified": .bool(true)
            ]),
            "audit_event_id": .string("audit-1")
        ]))

        XCTAssertEqual(recorder.drains.count, 1)
        XCTAssertEqual(recorder.drains.first?.action, .resume)
        XCTAssertEqual(recorder.drains.first?.item.category, .suspendedSubagent)
        XCTAssertEqual(recorder.drains.first?.item.id, "wkr_a1")
        XCTAssertEqual(recorder.drains.first?.decidedAtTurn, 42)
        XCTAssertEqual(recorder.drains.first?.settlementAgentSessionId, "sess_drain")
        XCTAssertEqual(recorder.drains.first?.signedAt?.value, "2026-05-22T17:00:00Z")
        XCTAssertEqual(recorder.drains.first?.signedAt?.signatureVerified, true)
        XCTAssertEqual(recorder.drains.first?.auditEventId, "audit-1")
    }

    func testDrainDecisionDecodesFromMetaHarnDecisionKey() {
        let recorder = ChannelDecodeRecorder()
        let server = makeServer(delegate: recorder)

        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("drain_decision"),
            "_meta": .object([
                "harn": .object([
                    "decision": .object([
                        "pipeline_id": .string("settlement.drain"),
                        "item": .object([
                            "category": .string("queued_trigger"),
                            "id": .string("trig_q1"),
                            "summary": .string("queued trigger")
                        ]),
                        "action": .string("defer"),
                        "reason": .string("rate limited"),
                        "decided_at_turn": .int(7),
                        "settlement_agent_session_id": .string("sess_drain_meta")
                    ])
                ])
            ])
        ]))

        XCTAssertEqual(recorder.drains.first?.action, .deferItem)
        XCTAssertEqual(recorder.drains.first?.item.category, .queuedTrigger)
        XCTAssertEqual(recorder.drains.first?.decidedAtTurn, 7)
    }

    func testDrainDecisionMissingRequiredFieldsIsIgnored() {
        let recorder = ChannelDecodeRecorder()
        let server = makeServer(delegate: recorder)

        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("drain_decision"),
            "reason": .string("not enough fields to decode")
        ]))

        XCTAssertTrue(recorder.drains.isEmpty)
    }

    func testPreDrainUnsettledStateEmitsWarning() {
        let recorder = ChannelDecodeRecorder()
        let server = makeServer(delegate: recorder)

        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("on_unsettled_detected"),
            "pipeline_id": .string("pipeline-abc"),
            "unsettled": .object([
                "suspended_subagents": .array([.string("w1"), .string("w2")]),
                "queued_triggers": .int(1)
            ])
        ]))

        XCTAssertEqual(
            recorder.warnings,
            ["Pre-finish drain warning: pipeline-abc has 3 unsettled items."]
        )
    }
}

private final class ChannelDecodeRecorder: AgentDelegate {
    private struct State {
        var emits: [ChannelEmitReceipt] = []
        var matches: [ChannelMatchReceipt] = []
        var drains: [DrainDecision] = []
        var warnings: [String] = []
    }
    private let state = MutexBox(initialState: State())

    var emits: [ChannelEmitReceipt] { state.withLock { $0.emits } }
    var matches: [ChannelMatchReceipt] { state.withLock { $0.matches } }
    var drains: [DrainDecision] { state.withLock { $0.drains } }
    var warnings: [String] { state.withLock { $0.warnings } }

    func agentDidObserveChannelEmit(_ receipt: ChannelEmitReceipt) {
        state.withLock { $0.emits.append(receipt) }
    }
    func agentDidObserveChannelMatch(_ receipt: ChannelMatchReceipt) {
        state.withLock { $0.matches.append(receipt) }
    }
    func agentDidObserveDrainDecision(_ decision: DrainDecision) {
        state.withLock { $0.drains.append(decision) }
    }
    func agentDidReceiveWarning(_ message: String) {
        state.withLock { $0.warnings.append(message) }
    }
}
