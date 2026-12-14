import Foundation
import XCTest
@testable import BurinCore

/// Protocol-drift gate for Harn's typed `session/update` payloads, the Swift
/// half of the pair described in `scripts/check-session-update-consumers.ts`.
///
/// Each fixture is one canonical adapter-shaped frame carrying every required
/// identity field Harn's schema declares, with a value unique to that field.
/// A required identity field Harn adds is absent from these fixtures, so its
/// kind stops decoding here before it can be silently dropped in the product.
///
/// The fixtures are written by hand from the schema rather than generated
/// from it: a fixture built from the same source it is checked against would
/// pass vacuously.
final class TypedSessionUpdateTests: XCTestCase {
    /// One canonical frame per advertised kind. Values beginning `identity-`
    /// are the required identity fields the decode must carry through.
    static let fixtures: [(kind: String, update: [String: ACPValue])] = [
        ("artifact", harn([
            "artifactId": .string("identity-artifact-id"),
            "title": .string("identity-artifact-title"),
            "spec": .object(["kind": .string("identity-artifact-spec")]),
            "metadata": .object(["source": .string("identity-artifact-metadata")]),
            "provenance": .object(["tool": .string("identity-artifact-provenance")])
        ], kind: "artifact")),
        // The only advertised extension whose identity rides at the update
        // root rather than under `_meta.harn`.
        ("available_commands_update", [
            "sessionUpdate": .string("available_commands_update"),
            "availableCommands": .array([
                .object(["name": .string("identity-available-commands")])
            ])
        ]),
        ("fs_watch", harn([
            "subscriptionId": .string("identity-subscription-id"),
            "events": .array([.object(["path": .string("identity-fs-watch-events")])])
        ], kind: "fs_watch")),
        ("handoff", harn([
            "handoffId": .string("identity-handoff-id"),
            "artifactId": .string("identity-handoff-artifact-id"),
            "handoff": .object(["summary": .string("identity-handoff-body")])
        ], kind: "handoff")),
        ("hitl_request", harn([
            "requestId": .string("identity-hitl-request-id"),
            "kind": .string("identity-hitl-request-kind"),
            "payload": .object(["prompt": .string("identity-hitl-request-payload")])
        ], kind: "hitl_request")),
        ("hitl_resolved", harn([
            "requestId": .string("identity-hitl-resolved-id"),
            "kind": .string("identity-hitl-resolved-kind"),
            "outcome": .object(["decision": .string("identity-hitl-resolved-outcome")])
        ], kind: "hitl_resolved")),
        ("inference_speed", harn([
            "callId": .string("identity-inference-call-id"),
            "provider": .string("identity-inference-provider"),
            "model": .string("identity-inference-model"),
            "phase": .string("responding"),
            "isFinal": .bool(false),
            "elapsedMs": .int(120),
            "outputTokens": .int(8),
            "tokenSource": .string("provider")
        ], kind: "inference_speed")),
        ("live_session_client", harn([
            "action": .string("identity-live-session-action"),
            "state": .object(["phase": .string("identity-live-session-state")])
        ], kind: "live_session_client")),
        ("log", harn([
            "message": .string("identity-log-message"),
            "level": .string("identity-log-level")
        ], kind: "log")),
        ("progress", harn([
            "message": .string("identity-progress-message"),
            "phase": .string("identity-progress-phase")
        ], kind: "progress")),
        ("reminder_emitted", harn([
            "reminder": .object([
                "reminderId": .string("identity-reminder-id"),
                "tags": .array([.string("identity-reminder-tag")]),
                "body": .string("identity-reminder-body"),
                "roleHint": .string("system"),
                "renderedRole": .string("system"),
                "source": .string("hook"),
                "ttlTurns": .null
            ])
        ], kind: "reminder_emitted")),
        ("skill_activated", harn([
            "skillName": .string("identity-skill-activated-name"),
            "iteration": .int(7)
        ], kind: "skill_activated")),
        ("skill_deactivated", harn([
            "skillName": .string("identity-skill-deactivated-name")
        ], kind: "skill_deactivated")),
        ("skill_narrow", harn([
            "removedTools": .array([.string("identity-skill-narrow-removed")]),
            "remainingTools": .array([.string("identity-skill-narrow-remaining")])
        ], kind: "skill_narrow")),
        ("skill_scope_tools", harn([
            "skillName": .string("identity-skill-scope-name"),
            "allowedTools": .array([.string("identity-skill-scope-allowed")])
        ], kind: "skill_scope_tools")),
        ("stance_transition", harn([
            "phase": .string("identity-stance-phase")
        ], kind: "stance_transition")),
        // A turn Harn opened itself; its fields ride at the update root.
        ("state_update", [
            "sessionUpdate": .string("state_update"),
            "state": .string("idle"),
            "stopReason": .string("identity-state-stop-reason")
        ]),
        ("tool_search_query", harn([
            "toolUseId": .string("identity-tool-search-query-use-id"),
            "name": .string("identity-tool-search-query-name"),
            "query": .object(["query": .string("identity-tool-search-query-text")])
        ], kind: "tool_search_query")),
        ("tool_search_result", harn([
            "toolUseId": .string("identity-tool-search-result-use-id"),
            "promoted": .array([.string("identity-tool-search-result-promoted")])
        ], kind: "tool_search_result")),
        // Every key the tightened schema requires. `_meta.harn` went from
        // three required keys to nineteen, and this fixture named three of
        // them, so it decoded under the pin and could not decode under the
        // candidate. The Rust half carries the same nineteen.
        //
        // READING THE VALUES BELOW. A value carrying the `identity-` prefix is
        // one `identitySentinels` collects and
        // `testNoRequiredIdentityFieldIsDroppedByTheDecode` asserts survives a
        // round trip. Only keys the pinned bindings model are written here.
        //
        // The distinction is load-bearing in the other direction. The sentinel
        // walk re-serializes through whichever generated struct is compiled
        // in, so an `identity-` value on a key the pin does not model would be
        // dropped on the way back and read as exactly the drift this gate
        // exists to catch. Those keys are therefore NOT rows in this table.
        // They are filled from the canonical receipt by
        // `compactionFrameStatingTheCandidatesKeys` below, so the frame states
        // the candidate's whole required set without this table claiming a
        // sentinel the pin cannot carry. Each one joins the table as an
        // `identity-` row on the repin that models it, and is named in
        // `optionalUnderTheCurrentPin` until then.
        ("transcript_compacted", compactionFrameStatingTheCandidatesKeys([
            "mode": .string("identity-transcript-compacted-mode"),
            "strategy": .string("identity-transcript-compacted-strategy"),
            "snapshotAssetId": .string("identity-transcript-compacted-asset"),
            "reason": .string("identity-transcript-compacted-reason"),
            "receiptId": .string("identity-transcript-compacted-receipt"),
            "schemaVersion": .int(1),
            "engineStrategy": .string("identity-transcript-compacted-engine-strategy"),
            "archivedMessages": .int(12),
            "estimatedTokensBefore": .int(2000),
            "estimatedTokensAfter": .int(400),
            "instructionMode": .string("identity-transcript-compacted-instruction-mode"),
            "instructionSource": .string("identity-transcript-compacted-instruction-source"),
            "compactionPolicy": .object(["policy": .string("identity-transcript-compacted-policy")]),
            "recap": .object(["summary": .string("identity-transcript-compacted-recap")])
        ])),
        ("transcript_projected", harn([
            "policy": .string("identity-transcript-projected-policy"),
            "reason": .string("identity-transcript-projected-reason")
        ], kind: "transcript_projected")),
        ("worker_update", harn([
            "workerId": .string("identity-worker-id"),
            "event": .string("identity-worker-event"),
            "status": .string("identity-worker-status"),
            "terminal": .bool(false),
            "metadata": .object(["task": .string("identity-worker-metadata")])
        ], kind: "worker_update"))
    ]

    /// The compaction frame: the rows above, plus every remaining key the
    /// canonical receipt states, taken from the receipt itself.
    ///
    /// The candidate requires nineteen keys and the current pin models
    /// fourteen of them. A frame short of the other five could not decode
    /// under the candidate, and writing them here as literal rows put values
    /// in this table for keys the compiled bindings drop on a round trip.
    /// Taking them from the canonical receipt keeps both facts true at once,
    /// and keeps one owner for what the candidate requires.
    ///
    /// An unreadable receipt yields the rows alone, which fails
    /// `testTheCompactionFixtureStatesTheCanonicalReceiptsKeys` by name rather
    /// than passing with a short frame.
    private static func compactionFrameStatingTheCandidatesKeys(
        _ modelledByThePin: [String: ACPValue]
    ) -> [String: ACPValue] {
        let canonical = (try? TranscriptCompactedReceiptFixture.body()) ?? [:]
        var body = modelledByThePin
        for (key, value) in canonical where body[key] == nil {
            body[key] = value
        }
        return harn(body, kind: "transcript_compacted")
    }

    /// Wrap one `_meta.harn` body in the update envelope Harn actually emits.
    private static func harn(
        _ body: [String: ACPValue],
        kind: String
    ) -> [String: ACPValue] {
        [
            "sessionUpdate": .string(kind),
            "_meta": .object(["harn": .object(body)])
        ]
    }

    /// The unique values a fixture put in required identity positions.
    private static func identitySentinels(_ value: ACPValue) -> [String] {
        var found: [String] = []
        func walk(_ value: ACPValue) {
            if let text = value.stringValue, text.hasPrefix("identity-") {
                found.append(text)
                return
            }
            if let items = value.arrayValue {
                items.forEach(walk)
                return
            }
            if let entries = value.objectValue {
                entries.values.forEach(walk)
            }
        }
        walk(value)
        return found
    }

    func testEveryAdvertisedKindHasAFixture() throws {
        // `scripts/check-session-update-consumers.ts` proves the consumer
        // switch names exactly the kinds the generated union carries. This
        // asserts the fixtures below cover that same set, so a kind cannot be
        // consumed structurally while no frame of it is ever decoded.
        let covered = Set(Self.fixtures.map(\.kind))
        XCTAssertEqual(covered.count, Self.fixtures.count, "fixture kinds must be distinct")
        let advertised = try Self.advertisedKindsFromConsumerSwitch()
        XCTAssertEqual(covered, advertised)
    }

    /// The kinds the Swift consumer switch names, read from its source. The
    /// switch itself stops compiling when Harn's generated union gains a case,
    /// so this reaches the advertised set without a second hand-kept list.
    private static func advertisedKindsFromConsumerSwitch() throws -> Set<String> {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // BurinCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // repository root
            .appendingPathComponent("Sources/BurinCore/ACP/HarnSessionUpdatePayload.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        let kinds = text
            .split(separator: "\n")
            .compactMap { line -> String? in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("case ."),
                      let range = trimmed.range(of: "return \"") else {
                    return nil
                }
                let rest = trimmed[range.upperBound...]
                guard let close = rest.firstIndex(of: "\"") else { return nil }
                return String(rest[..<close])
            }
        XCTAssertFalse(kinds.isEmpty, "the consumer switch named no kinds, so this would pass vacuously")
        return Set(kinds)
    }

    func testEveryAdvertisedKindDecodesThroughItsGeneratedStruct() throws {
        for fixture in Self.fixtures {
            guard case .typed(let payload) = HarnSessionUpdatePayload.decode(fixture.update) else {
                XCTFail("\(fixture.kind) did not decode through its generated struct")
                continue
            }
            XCTAssertEqual(HarnSessionUpdatePayload.kind(of: payload), fixture.kind)
        }
    }

    func testNoRequiredIdentityFieldIsDroppedByTheDecode() throws {
        for fixture in Self.fixtures {
            let expected = Self.identitySentinels(.object(fixture.update))
            XCTAssertFalse(
                expected.isEmpty,
                "\(fixture.kind) fixture carries no identity value, so this would pass vacuously"
            )
            guard case .typed(let payload) = HarnSessionUpdatePayload.decode(fixture.update) else {
                XCTFail("\(fixture.kind) did not decode")
                continue
            }
            let data = try JSONEncoder().encode(payload)
            let roundTripped = try JSONDecoder().decode(ACPValue.self, from: data)
            let carried = Set(Self.identitySentinels(roundTripped))
            for value in expected {
                XCTAssertTrue(
                    carried.contains(value),
                    "\(fixture.kind) dropped `\(value)` — the generated struct does not carry it"
                )
            }
        }
    }

    /// Keys a fixture carries for the candidate's sake, which the pinned
    /// bindings still treat as optional.
    ///
    /// Whether removing one of these refuses is a fact about which runtime is
    /// compiled in, not about the contract, so asserting either way would
    /// assert the pin. The Rust half keeps the same list for the same reason,
    /// and both shrink to nothing once the pin is the runtime that requires
    /// them. `snapshotAssetId` is deliberately absent: it is optional in the
    /// generated struct but the generated decoder reads it unconditionally,
    /// so its removal is refused and that refusal is a contract fact.
    private static let optionalUnderTheCurrentPin: Set<String> = [
        "reason",
        "receiptId",
        "schemaVersion",
        "engineStrategy",
        "requestedStrategy",
        "resolvedThresholdTokens",
        "thresholdSource",
        "hardLimitTokens",
        "archivedMessages",
        "estimatedTokensBefore",
        "estimatedTokensAfter",
        "instructionMode",
        "instructionSource",
        "compactionPolicy",
        "recap",
        "sourceMeasurement"
    ]

    func testAMissingRequiredIdentityFieldIsRefusedNotHalfDecoded() throws {
        // Negative control for the claim above: the decode must reject, so a
        // fixture that silently lost a field could not read as a pass.
        for fixture in Self.fixtures {
            guard let body = fixture.update["_meta"]?["harn"]?.objectValue else { continue }
            var exercised = 0
            for field in body.keys {
                if fixture.kind == "transcript_compacted",
                   Self.optionalUnderTheCurrentPin.contains(field) {
                    continue
                }
                var broken = body
                broken.removeValue(forKey: field)
                var update = fixture.update
                update["_meta"] = .object(["harn": .object(broken)])
                guard case .refused = HarnSessionUpdatePayload.decode(update) else {
                    XCTFail("\(fixture.kind) without `\(field)` must be refused, not decoded")
                    continue
                }
                exercised += 1
            }
            XCTAssertGreaterThan(
                exercised,
                0,
                "\(fixture.kind) has every key exempted, so its negative control asserts nothing"
            )
        }
    }

    /// This fixture states the same key set as the canonical receipt, which
    /// is what makes the candidate contract cover it.
    ///
    /// The fixture cannot BE the canonical receipt: it needs `identity-`
    /// sentinels the drift walk traces, which the canonical receipt's
    /// Harn-shaped values are not. So the two are tied by their keys instead.
    /// `typed_session_updates.rs` holds the canonical receipt to Harn's
    /// vendored candidate contract key by key, so a candidate that requires a
    /// twentieth key reds there, and this brings the same answer to Swift
    /// without a second vendored contract.
    func testTheCompactionFixtureStatesTheCanonicalReceiptsKeys() throws {
        guard let body = Self.fixtures
            .first(where: { $0.kind == "transcript_compacted" })?
            .update["_meta"]?["harn"]?.objectValue
        else {
            return XCTFail("the compaction fixture")
        }
        let canonical = try TranscriptCompactedReceiptFixture.body()
        XCTAssertEqual(
            Set(body.keys),
            Set(canonical.keys),
            "the drift fixture and the canonical receipt must state the same keys, or only one of them is held to the candidate contract"
        )
    }

    /// The exemption list is the one way the control above can quietly stop
    /// asserting, so it is held to the fixture rather than trusted. A key that
    /// leaves the fixture, or is renamed, must take its exemption with it.
    func testEveryPinExemptionNamesAKeyTheFixtureCarries() throws {
        guard let body = Self.fixtures
            .first(where: { $0.kind == "transcript_compacted" })?
            .update["_meta"]?["harn"]?.objectValue
        else {
            return XCTFail("the compaction fixture")
        }
        for field in Self.optionalUnderTheCurrentPin {
            XCTAssertNotNil(
                body[field],
                "the compaction fixture has no `\(field)`, so its pin exemption excuses nothing"
            )
        }
    }

    func testAnUnadvertisedDiscriminatorIsUnmodeledNotRefused() throws {
        // `call_progress` is a real Harn vendor update that is deliberately
        // not a typed extension. Telling it apart from a contract violation is
        // what lets the product forward one and report the other.
        let update: [String: ACPValue] = [
            "sessionUpdate": .string("call_progress"),
            "visibleDelta": .string("hello")
        ]
        guard case .unmodeled = HarnSessionUpdatePayload.decode(update) else {
            return XCTFail("an unadvertised discriminator must read as unmodeled")
        }
    }
}

extension TranscriptACPRouter {
    /// Fixtures enter through the same generated decoder as the native host.
    @discardableResult
    func routeTypedFixture(
        updateType: String,
        envelope: [String: ACPValue],
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> TranscriptEntry? {
        var update = envelope["update"]?.objectValue ?? envelope
        update["sessionUpdate"] = .string(updateType)
        switch HarnSessionUpdatePayload.decode(update) {
        case .typed(let payload): return route(payload)
        case .refused(let reason):
            XCTFail("\(updateType) fixture violates Harn's contract: \(reason)", file: file, line: line)
        case .unmodeled:
            XCTFail("\(updateType) is not a typed Harn update", file: file, line: line)
        }
        return nil
    }
}
