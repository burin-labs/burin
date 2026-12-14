//
//  TranscriptACPRouterTests.swift
//  BurinCoreTests
//
//  Verifies `TranscriptACPRouter` — the Phase B2 mapper that translates
//  canonical ACP `tool_call` / `tool_call_update` envelopes into
//  `TranscriptStore` mutations.
//
//  Coverage:
//  - Full forward lifecycle: parsing → pendingExecution → executing →
//    completed / failed / parseAborted.
//  - Out-of-order: update arrives before initial tool_call.
//  - Missing optional fields: no kind, no executor, no durations (older
//    harn binary).
//  - All `error_category` values in `ToolCallError.Category`.
//  - `parse_aborted` terminal path (H3 abandoned candidate).
//  - `executor` wire shapes: bare string + MCP object.
//  - Unknown / missing status falls back gracefully.
//

import XCTest
@testable import BurinCore

final class TranscriptACPRouterTests: XCTestCase {

    // MARK: - Helpers

    func makeRouter() -> (TranscriptACPRouter, TranscriptStore) {
        let store = TranscriptStore()
        let router = TranscriptACPRouter(store: store)
        return (router, store)
    }

    private func toolCall(
        id: String,
        name: String? = nil,
        title: String? = nil,
        kind: String? = nil,
        parsing: Bool? = nil,
        rawInput: ACPValue? = nil
    ) -> [String: ACPValue] {
        var env: [String: ACPValue] = ["toolCallId": .string(id)]
        if let name { env["name"] = .string(name) }
        if let title { env["title"] = .string(title) }
        if let kind { env["kind"] = .string(kind) }
        if let parsing { env["parsing"] = .bool(parsing) }
        if let rawInput { env["rawInput"] = rawInput }
        return env
    }

    private func toolCallUpdate(
        id: String,
        status: String,
        name: String? = nil,
        parsing: Bool? = nil,
        rawInput: ACPValue? = nil,
        rawInputPartial: String? = nil,
        rawOutput: ACPValue? = nil,
        error: String? = nil,
        errorCategory: String? = nil,
        totalDurationMs: Int? = nil,
        executionDurationMs: Int? = nil,
        executor: ACPValue? = nil
    ) -> [String: ACPValue] {
        var env: [String: ACPValue] = [
            "toolCallId": .string(id),
            "status": .string(status)
        ]
        if let name { env["name"] = .string(name) }
        if let rawInput { env["rawInput"] = rawInput }
        if let rawInputPartial { env["rawInputPartial"] = .string(rawInputPartial) }
        if let rawOutput { env["rawOutput"] = rawOutput }
        if let parsing { env["parsing"] = .bool(parsing) }
        if let error { env["error"] = .string(error) }
        if let errorCategory { env["errorCategory"] = .string(errorCategory) }
        if let totalDurationMs { env["totalDurationMs"] = .int(totalDurationMs) }
        if let executionDurationMs { env["executionDurationMs"] = .int(executionDurationMs) }
        if let executor { env["executor"] = executor }
        return env
    }

    // MARK: - Initial tool_call

    func testStopSettlesOnlyThisTurnsCallsAndIgnoresLateProgress() {
        let (router, store) = makeRouter()
        let other = TranscriptACPRouter(store: store)
        other.route(updateType: "tool_call", envelope: toolCall(id: "other", name: "look"))
        router.route(updateType: "tool_call", envelope: toolCall(id: "finished", name: "look"))
        router.route(updateType: "tool_call_update", envelope: toolCallUpdate(id: "finished", status: "completed"))
        router.route(updateType: "tool_call", envelope: toolCall(id: "wait", name: "wait_command"))
        router.route(updateType: "tool_call_update", envelope: toolCallUpdate(id: "wait", status: "in_progress"))

        router.requestStop()
        XCTAssertEqual(store.toolCall(for: "wait")?.lifecycle, .executing)
        router.route(updateType: "tool_call_update", envelope: toolCallUpdate(id: "wait", status: "failed", error: "late"))
        XCTAssertEqual(store.toolCall(for: "wait")?.lifecycle, .executing)
        router.settleStoppedToolCalls()
        XCTAssertEqual(store.toolCall(for: "wait")?.lifecycle, .stopped)
        XCTAssertNotNil(store.toolCall(for: "wait")?.endedAt)
        XCTAssertEqual(store.toolCall(for: "other")?.lifecycle, .pendingExecution)
        XCTAssertEqual(store.toolCall(for: "finished")?.lifecycle, .completed)

        router.route(updateType: "tool_call_update", envelope: toolCallUpdate(id: "wait", status: "in_progress"))
        XCTAssertEqual(store.toolCall(for: "wait")?.lifecycle, .stopped)
        router.route(updateType: "tool_call_update", envelope: toolCallUpdate(id: "wait", status: "failed", errorCategory: "cancelled"))
        XCTAssertEqual(store.toolCall(for: "wait")?.lifecycle, .stopped)
        router.route(updateType: "tool_call_update", envelope: toolCallUpdate(id: "wait", status: "failed", error: "execution failed"))
        XCTAssertEqual(store.toolCall(for: "wait")?.lifecycle, .stopped)
    }

    func testStoppedRouterCannotSettleReusedCallID() throws {
        let (router, store) = makeRouter()
        router.route(updateType: "tool_call", envelope: toolCall(id: "same", name: "wait_command"))
        router.requestStop()
        let firstStart = try XCTUnwrap(store.toolCall(for: "same")?.startedAt)
        store.apply(.beginToolCall(
            toolCallId: "same", name: "wait_command", kind: .execute,
            lifecycle: .pendingExecution, startedAt: firstStart
        ))
        store.apply(.updateToolCall(toolCallId: "same", patch: ToolCallPatch(lifecycle: .executing)))
        router.settleStoppedToolCalls()
        router.route(updateType: "tool_call_update", envelope: toolCallUpdate(id: "same", status: "completed"))
        XCTAssertEqual(store.toolCall(for: "same")?.lifecycle, .executing)
    }

    func testInitialToolCallCreatesPendingEntry() {
        let (router, store) = makeRouter()
        router.route(
            updateType: "tool_call",
            envelope: toolCall(id: "tc1", name: "read_file", title: "Read file.ts")
        )

        let entry = store.toolCall(for: "tc1")
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.name, "read_file")
        XCTAssertEqual(entry?.lifecycle, .pendingExecution)
    }

    func testInitialToolCallWithParsingFlagCreatesParsingEntry() {
        let (router, store) = makeRouter()
        router.route(
            updateType: "tool_call",
            envelope: toolCall(id: "tc2", name: "edit_file", parsing: true)
        )

        let entry = store.toolCall(for: "tc2")
        XCTAssertEqual(entry?.lifecycle, .parsing)
    }

    func testInitialToolCallSetsKindWhenPresent() {
        let (router, store) = makeRouter()
        router.route(
            updateType: "tool_call",
            envelope: toolCall(id: "tc3", name: "search", kind: "search")
        )

        XCTAssertEqual(store.toolCall(for: "tc3")?.kind, .search)
    }

    func testInitialToolCallSetsRawInputWhenNotParsing() {
        let (router, store) = makeRouter()
        let input: ACPValue = .object(["path": .string("/foo.ts")])
        router.route(
            updateType: "tool_call",
            envelope: toolCall(id: "tc4", name: "read_file", rawInput: input)
        )

        XCTAssertEqual(store.toolCall(for: "tc4")?.rawInput, input)
    }

    func testInitialToolCallSetsRawInputPartialWhenParsing() {
        let (router, store) = makeRouter()
        let partial: ACPValue = .string("{\"path\": \"/foo")
        router.route(
            updateType: "tool_call",
            envelope: toolCall(id: "tc5", name: "read_file", parsing: true, rawInput: partial)
        )

        XCTAssertNil(store.toolCall(for: "tc5")?.rawInput)
        XCTAssertEqual(store.toolCall(for: "tc5")?.rawInputPartial, "{\"path\": \"/foo")
    }

    func testInitialToolCallWithEmptyIdIsNoOp() {
        let (router, store) = makeRouter()
        router.route(
            updateType: "tool_call",
            envelope: toolCall(id: "")
        )
        XCTAssertEqual(store.count, 0)
    }

    // MARK: - Reminder lifecycle

    func testReminderEmittedRoutesFromHarnMetadata() {
        let (router, store) = makeRouter()
        router.routeTypedFixture(updateType: "reminder_emitted", envelope: [
            "sessionUpdate": .string("reminder_emitted"),
            "_meta": .object([
                "harn": .object([
                    "reminder": .object([
                        "reminderId": .string("reminder-1"),
                        "tags": .array([.string("token_pressure"), .string("severity=WARNING")]),
                        "body": .string("Context is at 85% of model window."),
                        "roleHint": .string("developer"),
                        "renderedRole": .string("developer"),
                        "source": .string("stdlib_provider"),
                        "ttlTurns": .int(2)
                    ])
                ])
            ])
        ])

        guard case .reminder(let reminder)? = store.entries.first else {
            return XCTFail("expected reminder entry")
        }
        XCTAssertEqual(reminder.reminderID, "reminder-1")
        XCTAssertEqual(reminder.tags, ["token_pressure", "severity=WARNING"])
        XCTAssertEqual(reminder.body, "Context is at 85% of model window.")
        XCTAssertEqual(reminder.roleHint, "developer")
        XCTAssertEqual(reminder.renderedRole, "developer")
        XCTAssertEqual(reminder.source, "stdlib_provider")
        XCTAssertEqual(reminder.ttlTurnsRemaining, 2)
    }

    func testReminderReplayUpdatesExistingEntry() throws {
        let (router, store) = makeRouter()
        let first = try XCTUnwrap(TypedSessionUpdateTests.fixtures.first { $0.kind == "reminder_emitted" }?.update)
        var replacement = first
        var reminder = try XCTUnwrap(first["_meta"]?["harn"]?["reminder"]?.objectValue)
        reminder["body"] = .string("new body")
        reminder["ttlTurns"] = .int(4)
        replacement["_meta"] = .object(["harn": .object(["reminder": .object(reminder)])])

        router.routeTypedFixture(updateType: "reminder_emitted", envelope: first)
        router.routeTypedFixture(updateType: "reminder_emitted", envelope: replacement)

        XCTAssertEqual(store.count, 1)
        guard case .reminder(let stored)? = store.entries.first else {
            return XCTFail("expected deduped reminder entry")
        }
        XCTAssertEqual(stored.reminderID, "identity-reminder-id")
        XCTAssertEqual(stored.body, "new body")
        XCTAssertEqual(stored.ttlTurnsRemaining, 4)
    }

    // MARK: - Transcript projection lifecycle

    func testTranscriptProjectedRoutesFromHarnMetadata() {
        let (router, store) = makeRouter()
        router.routeTypedFixture(updateType: "transcript_projected", envelope: [
            "sessionUpdate": .string("transcript_projected"),
            "_meta": .object([
                "harn": .object([
                    "policy": .string("clean_tool_repair"),
                    "reason": .string("tool_call_repair_squashed"),
                    "prefixHash": .string("sha256:abc123def4567890"),
                    "keptCount": .int(3),
                    "droppedCount": .int(2),
                    "providerSafetyBlocked": .bool(false)
                ])
            ])
        ])

        guard case .transcriptProjection(let projection)? = store.entries.first else {
            return XCTFail("expected transcript projection entry")
        }
        XCTAssertEqual(projection.policy, "clean_tool_repair")
        XCTAssertEqual(projection.reason, "tool_call_repair_squashed")
        XCTAssertEqual(projection.prefixHash, "sha256:abc123def4567890")
        XCTAssertEqual(projection.keptCount, 3)
        XCTAssertEqual(projection.droppedCount, 2)
        XCTAssertFalse(projection.providerSafetyBlocked)
    }

    func testTranscriptProjectionWithoutPrefixHashDoesNotCreateMarker() throws {
        let (router, store) = makeRouter()
        let fixture = try XCTUnwrap(TypedSessionUpdateTests.fixtures.first { $0.kind == "transcript_projected" }?.update)
        XCTAssertNil(router.routeTypedFixture(updateType: "transcript_projected", envelope: fixture))
        XCTAssertEqual(store.count, 0)
    }

    func testTranscriptCompactedRoutesInstructionMetadata() throws {
        let (router, store) = makeRouter()
        router.routeTypedFixture(updateType: "transcript_compacted", envelope: try TranscriptCompactedReceiptFixture.envelope(overriding: [
            "strategy": .string("llm"),
            "requestedStrategy": .string("llm"),
            "engineStrategy": .string("llm"),
            "archivedMessages": .int(4),
            "estimatedTokensBefore": .int(1200),
            "estimatedTokensAfter": .int(300),
            "instructionSource": .string("ide"),
            "compactionPolicy": .object([
                "instructions": .string("Preserve failing test output."),
                "instruction_mode": .string("extend"),
                "instruction_source": .string("ide")
            ])
        ]))

        guard case .transcriptCompaction(let compaction)? = store.entries.first else {
            return XCTFail("expected transcript compaction entry")
        }
        XCTAssertEqual(compaction.mode, "auto")
        XCTAssertEqual(compaction.strategy, "llm")
        XCTAssertEqual(compaction.archivedMessages, 4)
        XCTAssertEqual(compaction.estimatedTokensBefore, 1200)
        XCTAssertEqual(compaction.estimatedTokensAfter, 300)
        XCTAssertEqual(compaction.instructionMode, "extend")
        XCTAssertEqual(compaction.instructionSource, "ide")
        XCTAssertEqual(compaction.instructions, "Preserve failing test output.")
    }

    func testTranscriptCompactedRoutesTheAppliedStrategy() throws {
        // burin#7615: the receipt names the engine strategy that ran so a
        // summarized compaction served by masking is visible in the row.
        let (router, store) = makeRouter()
        router.routeTypedFixture(updateType: "transcript_compacted", envelope: try TranscriptCompactedReceiptFixture.envelope(overriding: [
            "strategy": .string("llm"),
            "requestedStrategy": .string("llm"),
            "engineStrategy": .string("observation_mask"),
            "archivedMessages": .int(4)
        ]))

        guard case .transcriptCompaction(let compaction)? = store.entries.first else {
            return XCTFail("expected transcript compaction entry")
        }
        XCTAssertEqual(compaction.engineStrategy, "observation_mask")
        XCTAssertEqual(compaction.requestedStrategy, "llm")
        XCTAssertEqual(compaction.divergentAppliedStrategy, "observation_mask")

        let agreeing = TranscriptCompactionEntry(
            mode: "auto",
            strategy: "llm",
            engineStrategy: "llm",
            archivedMessages: 4,
            estimatedTokensBefore: 100,
            estimatedTokensAfter: 40
        )
        XCTAssertNil(agreeing.divergentAppliedStrategy, "an agreeing receipt shows no applied strategy")
    }

    // MARK: - Subagent suspension lifecycle

    func testWorkerSuspendedRoutesParkedEntryFromSelfInitiator() {
        let (router, store) = makeRouter()
        router.routeTypedFixture(updateType: "worker_update", envelope: [
            "_meta": .object(["harn": .object([
                "workerId": .string("worker-self"),
                "workerName": .string("reviewer"),
                "event": .string("WorkerSuspended"),
                "status": .string("suspended"),
                "terminal": .bool(false),
                "metadata": .object([
                    "suspension": .object([
                        "reason": .string("waiting on review"),
                        "initiator": .string("self_initiated"),
                        "conditions": .object([
                            "trigger": .object([
                                "provider": .string("github"),
                                "kind": .string("pull_request"),
                                "number": .int(941)
                            ])
                        ])
                    ])
                ])
            ])])
        ])

        guard let entry = store.subagentSuspension(for: "worker-self") else {
            return XCTFail("expected subagent suspension")
        }
        XCTAssertEqual(entry.state, .parked)
        XCTAssertEqual(entry.workerName, "reviewer")
        XCTAssertEqual(entry.reason, "waiting on review")
        XCTAssertEqual(entry.conditions, .object([
            "trigger": .object([
                "provider": .string("github"),
                "kind": .string("pull_request"),
                "number": .int(941)
            ])
        ]))
    }

    func testWorkerUpdateSuspendedAndResumedPatchSameEntry() {
        let (router, store) = makeRouter()
        router.routeTypedFixture(updateType: "worker_update", envelope: [
            "_meta": .object([
                "harn": .object([
                    "workerId": .string("worker-operator"),
                    "workerName": .string("fixer"),
                    "workerMode": .string("sub_agent"),
                    "event": .string("WorkerSuspended"),
                    "status": .string("suspended"),
                    "terminal": .bool(false),
                    "metadata": .object([
                        "snapshot_path": .string(".harn/workers/worker-operator.json"),
                        "suspension": .object([
                            "reason": .string("operator paused"),
                            "initiator": .string("operator"),
                            "conditions": .object(["on_event": .string("user_resume")])
                        ])
                    ])
                ])
            ])
        ])
        router.routeTypedFixture(updateType: "worker_update", envelope: [
            "_meta": .object([
                "harn": .object([
                    "workerId": .string("worker-operator"),
                    "event": .string("WorkerResumed"),
                    "status": .string("running"),
                    "terminal": .bool(false),
                    "metadata": .object([:])
                ])
            ])
        ])

        XCTAssertEqual(store.count, 1)
        guard let entry = store.subagentSuspension(for: "worker-operator") else {
            return XCTFail("expected subagent suspension")
        }
        XCTAssertEqual(entry.state, .resumed)
        XCTAssertEqual(entry.workerName, "fixer")
        XCTAssertEqual(entry.mode, "sub_agent")
        XCTAssertEqual(entry.reason, "operator paused")
        XCTAssertEqual(entry.snapshotRef, ".harn/workers/worker-operator.json")
        XCTAssertEqual(entry.conditions, .object(["on_event": .string("user_resume")]))
    }

    // MARK: - Full forward lifecycle

    func testFullForwardLifecycle() {
        let (router, store) = makeRouter()
        let tcId = "lifecycle-1"
        let input: ACPValue = .object(["path": .string("/app.ts")])
        let output: ACPValue = .object(["text": .string("content here")])

        router.route(updateType: "tool_call",
                     envelope: toolCall(id: tcId, name: "read_file", kind: "read"))
        XCTAssertEqual(store.toolCall(for: tcId)?.lifecycle, .pendingExecution)

        router.route(updateType: "tool_call_update",
                     envelope: toolCallUpdate(id: tcId, status: "in_progress"))
        XCTAssertEqual(store.toolCall(for: tcId)?.lifecycle, .executing)

        router.route(updateType: "tool_call_update",
                     envelope: toolCallUpdate(
                        id: tcId, status: "completed",
                        rawInput: input, rawOutput: output,
                        totalDurationMs: 120, executionDurationMs: 80
                     ))

        let entry = store.toolCall(for: tcId)
        XCTAssertEqual(entry?.lifecycle, .completed)
        XCTAssertEqual(entry?.rawOutput, output)
        XCTAssertEqual(entry?.totalDurationMs, 120)
        XCTAssertEqual(entry?.executionDurationMs, 80)
        XCTAssertNil(entry?.rawInputPartial)
        XCTAssertNotNil(entry?.endedAt)
    }

    // MARK: - Parsing lifecycle (H3/H4)

    func testParsingLifecycleViaUpdates() {
        let (router, store) = makeRouter()
        let tcId = "h3-1"

        router.route(updateType: "tool_call",
                     envelope: toolCall(id: tcId, name: "edit_file", parsing: true))
        XCTAssertEqual(store.toolCall(for: tcId)?.lifecycle, .parsing)

        router.route(updateType: "tool_call_update",
                     envelope: toolCallUpdate(id: tcId, status: "pending", parsing: true,
                                              rawInputPartial: "{\"path\":\"f"))
        XCTAssertEqual(store.toolCall(for: tcId)?.lifecycle, .parsing)
        XCTAssertEqual(store.toolCall(for: tcId)?.rawInputPartial, "{\"path\":\"f")

        let finalInput: ACPValue = .object(["path": .string("foo.ts"), "content": .string("x")])
        router.route(updateType: "tool_call_update",
                     envelope: toolCallUpdate(id: tcId, status: "pending", parsing: false,
                                              rawInput: finalInput))
        XCTAssertEqual(store.toolCall(for: tcId)?.lifecycle, .pendingExecution)
        XCTAssertEqual(store.toolCall(for: tcId)?.rawInput, finalInput)
        XCTAssertNil(store.toolCall(for: tcId)?.rawInputPartial)
    }

    func testParseAbortedTerminal() {
        let (router, store) = makeRouter()
        let tcId = "abort-1"

        router.route(updateType: "tool_call",
                     envelope: toolCall(id: tcId, name: "edit_file", parsing: true))
        router.route(updateType: "tool_call_update",
                     envelope: toolCallUpdate(id: tcId, status: "failed",
                                              errorCategory: "parse_aborted"))

        let entry = store.toolCall(for: tcId)
        XCTAssertEqual(entry?.lifecycle, .parseAborted)
        XCTAssertTrue(entry?.lifecycle.isTerminal == true)
        XCTAssertNil(entry?.error)
    }
}

// MARK: - Failed, out-of-order, executor, optional fields, handoff, concurrent, channel tests
extension TranscriptACPRouterTests {

    // MARK: - Failed lifecycle with error categories (H2)

    /// The receipt Harn attaches to a call it batched past the running
    /// effect phase (bc#9389, same shape the TUI recorded under bc#9350).
    private func dispatchReceiptOutput(disposition: String) -> ACPValue {
        .object([
            "message": .string("[deferred `edit` tool call]\nThis call was NOT executed."),
            "dispatch_receipt": .object([
                "schema": .string("harn.agent_tool_batch_disposition.v1"),
                "disposition": .string(disposition),
                "reason": .string("effect_phase_boundary"),
                "tool_name": .string("edit")
            ])
        ])
    }

    func testCallHarnNeverRanLeavesNoFailedRowBesideItsRetry() {
        let (router, store) = makeRouter()
        router.route(updateType: "tool_call", envelope: toolCall(id: "tc_6", name: "edit"))
        router.route(updateType: "tool_call_update",
                     envelope: toolCallUpdate(id: "tc_6", status: "failed",
                                              rawOutput: dispatchReceiptOutput(disposition: "deferred"),
                                              errorCategory: "rejected_loop"))
        router.route(updateType: "tool_call", envelope: toolCall(id: "tc_7", name: "edit"))
        router.route(updateType: "tool_call_update",
                     envelope: toolCallUpdate(id: "tc_7", status: "completed",
                                              rawOutput: .object(["text": .string("Edited calc.py")])))

        XCTAssertNil(store.toolCall(for: "tc_6"), "a call that never ran must not read as a failed call")
        XCTAssertEqual(store.toolCall(for: "tc_7")?.lifecycle, .completed)
        XCTAssertEqual(store.entries.count, 1)
    }

    func testSkippedAfterBlockingResultLeavesNoRow() {
        let (router, store) = makeRouter()
        router.route(updateType: "tool_call", envelope: toolCall(id: "skip", name: "run"))
        router.route(updateType: "tool_call_update",
                     envelope: toolCallUpdate(
                        id: "skip",
                        status: "failed",
                        rawOutput: dispatchReceiptOutput(disposition: "skipped_after_blocking_result")
                     ))
        XCTAssertNil(store.toolCall(for: "skip"))
    }

    func testTopLevelDeferredReceiptLeavesNoRow() {
        let (router, store) = makeRouter()
        router.route(updateType: "tool_call", envelope: toolCall(id: "top", name: "edit"))
        var update = toolCallUpdate(id: "top", status: "failed")
        update["dispatch_receipt"] = dispatchReceiptOutput(disposition: "deferred")["dispatch_receipt"]
        router.route(updateType: "tool_call_update", envelope: update)
        XCTAssertNil(store.toolCall(for: "top"))
    }

    /// Harn keeps an `unknown` disposition in loop history as a real
    /// attempt, so the transcript keeps its failed row too.
    func testUnknownDispositionKeepsTheFailedRow() {
        let (router, store) = makeRouter()
        router.route(updateType: "tool_call", envelope: toolCall(id: "unk", name: "edit"))
        router.route(updateType: "tool_call_update",
                     envelope: toolCallUpdate(id: "unk", status: "failed",
                                              rawOutput: dispatchReceiptOutput(disposition: "unknown")))
        XCTAssertEqual(store.toolCall(for: "unk")?.lifecycle, .failed)
    }

    /// One table owns what a disposition means for Burin; the loop detector
    /// and the TUI read the same file. A Swift answer that drifts from it
    /// fails here, naming the case.
    func testEveryDispositionCaseMatchesTheSharedTable() throws {
        let table = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/BurinCore/Resources/pipeline-tests/fixtures/tool-batch-dispositions.json")
        let root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: table)) as? [String: Any]
        )
        let defaultSchema = try XCTUnwrap(root["schema"] as? String)
        let cases = try XCTUnwrap(root["cases"] as? [[String: Any]])
        XCTAssertFalse(cases.isEmpty, "the disposition table has cases")
        for entry in cases {
            let disposition = try XCTUnwrap(entry["disposition"] as? String)
            let receipt: ACPValue = .object([
                "schema": .string(entry["schema"] as? String ?? defaultSchema),
                "disposition": .string(disposition)
            ])
            var envelope: [String: ACPValue] = ["toolCallId": .string("t"), "status": .string("failed")]
            if entry["location"] as? String == "top_level" {
                envelope["dispatch_receipt"] = receipt
            } else {
                envelope["rawOutput"] = .object(["dispatch_receipt": receipt])
            }
            XCTAssertEqual(
                TranscriptACPRouter.toolCallNotDispatched(envelope),
                entry["not_executed"] as? Bool,
                "\(disposition) at \(entry["location"] ?? "?")"
            )
        }
    }

    func testExecutedReceiptKeepsTheFailedRow() {
        let (router, store) = makeRouter()
        router.route(updateType: "tool_call", envelope: toolCall(id: "ran", name: "edit"))
        router.route(updateType: "tool_call_update",
                     envelope: toolCallUpdate(id: "ran", status: "failed",
                                              rawOutput: dispatchReceiptOutput(disposition: "executed"),
                                              error: "old_string not found"))
        XCTAssertEqual(store.toolCall(for: "ran")?.lifecycle, .failed)
    }

    func testFailedWithSchemaValidationError() {
        let (router, store) = makeRouter()
        let tcId = "fail-schema"

        router.route(updateType: "tool_call",
                     envelope: toolCall(id: tcId, name: "write_file"))
        router.route(updateType: "tool_call_update",
                     envelope: toolCallUpdate(id: tcId, status: "failed",
                                              error: "missing required arg",
                                              errorCategory: "schema_validation"))

        let entry = store.toolCall(for: tcId)
        XCTAssertEqual(entry?.lifecycle, .failed)
        XCTAssertEqual(entry?.error?.category, .schemaValidation)
        XCTAssertEqual(entry?.error?.message, "missing required arg")
    }

    func testFailedWithPermissionDenied() {
        let (router, store) = makeRouter()
        let tcId = "fail-perm"

        router.route(updateType: "tool_call",
                     envelope: toolCall(id: tcId, name: "delete_file"))
        router.route(updateType: "tool_call_update",
                     envelope: toolCallUpdate(id: tcId, status: "failed",
                                              error: "user denied",
                                              errorCategory: "permission_denied"))

        XCTAssertEqual(store.toolCall(for: tcId)?.error?.category, .permissionDenied)
    }

    func testFailedWithUnknownCategoryFallsBack() {
        let (router, store) = makeRouter()
        let tcId = "fail-unknown"

        router.route(updateType: "tool_call",
                     envelope: toolCall(id: tcId, name: "run"))
        router.route(updateType: "tool_call_update",
                     envelope: toolCallUpdate(id: tcId, status: "failed",
                                              error: "exploded",
                                              errorCategory: "not_a_real_category"))

        XCTAssertEqual(store.toolCall(for: tcId)?.error?.category, .unknown)
    }

    func testFailedWithMissingCategoryFallsBack() {
        let (router, store) = makeRouter()
        let tcId = "fail-nocat"

        router.route(updateType: "tool_call",
                     envelope: toolCall(id: tcId, name: "run"))
        router.route(updateType: "tool_call_update",
                     envelope: toolCallUpdate(id: tcId, status: "failed",
                                              error: "something broke"))

        XCTAssertEqual(store.toolCall(for: tcId)?.lifecycle, .failed)
        XCTAssertEqual(store.toolCall(for: tcId)?.error?.category, .unknown)
    }

    // MARK: - Out-of-order update before initial tool_call

    func testLaterInitialToolCallMergesIntoPriorUpdate() {
        let (router, store) = makeRouter()
        let tcId = "ooo-2"

        router.route(updateType: "tool_call_update",
                     envelope: toolCallUpdate(id: tcId, status: "in_progress"))
        router.route(updateType: "tool_call",
                     envelope: toolCall(id: tcId, name: "search", kind: "search"))

        let entry = store.toolCall(for: tcId)
        // lifecycle should not regress from executing back to pendingExecution
        XCTAssertEqual(entry?.lifecycle, .executing)
        XCTAssertEqual(entry?.name, "search")
        XCTAssertEqual(entry?.kind, .search)
    }

    // MARK: - Executor wire shapes (H5)

    func testExecutorBareStringHarnBuiltin() {
        let (router, store) = makeRouter()
        let tcId = "exec-1"

        router.route(updateType: "tool_call",
                     envelope: toolCall(id: tcId, name: "list_files"))
        router.route(updateType: "tool_call_update",
                     envelope: toolCallUpdate(id: tcId, status: "completed",
                                              executor: .string("harn_builtin")))

        XCTAssertEqual(store.toolCall(for: tcId)?.executor, .harnBuiltin)
    }

    func testExecutorMCPServerObject() {
        let (router, store) = makeRouter()
        let tcId = "exec-2"

        let executorVal: ACPValue = .object([
            "kind": .string("mcp_server"),
            "serverName": .string("linear")
        ])
        router.route(updateType: "tool_call",
                     envelope: toolCall(id: tcId, name: "create_issue"))
        router.route(updateType: "tool_call_update",
                     envelope: toolCallUpdate(id: tcId, status: "completed",
                                              executor: executorVal))

        XCTAssertEqual(store.toolCall(for: tcId)?.executor, .mcpServer(name: "linear"))
    }

    func testExecutorUnknownStringRoundTrips() {
        let (router, store) = makeRouter()
        let tcId = "exec-3"

        router.route(updateType: "tool_call",
                     envelope: toolCall(id: tcId, name: "run"))
        router.route(updateType: "tool_call_update",
                     envelope: toolCallUpdate(id: tcId, status: "completed",
                                              executor: .string("future_executor")))

        XCTAssertEqual(store.toolCall(for: tcId)?.executor, .unknown("future_executor"))
    }

    // MARK: - Missing optional fields (older harn binary)

    func testCompletedWithNoOptionalFieldsSucceeds() {
        let (router, store) = makeRouter()
        let tcId = "minimal-1"

        router.route(updateType: "tool_call",
                     envelope: toolCall(id: tcId, name: "run"))
        router.route(updateType: "tool_call_update",
                     envelope: toolCallUpdate(id: tcId, status: "completed"))

        let entry = store.toolCall(for: tcId)
        XCTAssertEqual(entry?.lifecycle, .completed)
        XCTAssertNil(entry?.totalDurationMs)
        XCTAssertNil(entry?.executionDurationMs)
        XCTAssertNil(entry?.executor)
        XCTAssertNil(entry?.rawOutput)
    }

    // MARK: - Unknown/missing status

    func testUnknownStatusIsNoOpWithNoFields() {
        let (router, store) = makeRouter()
        let tcId = "unknown-status"

        router.route(updateType: "tool_call",
                     envelope: toolCall(id: tcId, name: "run"))
        let countBefore = store.count
        router.route(updateType: "tool_call_update",
                     envelope: ["toolCallId": .string(tcId), "status": .string("totally_new_status")])

        // Entry still exists; lifecycle unchanged
        XCTAssertEqual(store.count, countBefore)
        XCTAssertEqual(store.toolCall(for: tcId)?.lifecycle, .pendingExecution)
    }

    // MARK: - Non-tool-call update types are ignored

    func testNonToolCallUpdateTypeIsNoOp() {
        let (router, store) = makeRouter()
        router.route(updateType: "agent_message_chunk", envelope: ["text": .string("hi")])
        XCTAssertEqual(store.count, 0)
    }

    // MARK: - Handoff updates

    func testHandoffUpdateAppendsTypedTranscriptEvent() throws {
        let (router, store) = makeRouter()
        let routed = router.routeTypedFixture(updateType: "handoff", envelope: handoffEnvelope(
            handoffID: "handoff-1",
            artifactID: "artifact-1",
            task: "Review parser changes",
            reason: "Needs senior judgement"
        ))

        guard case .handoffEvent(let event) = routed else {
            XCTFail("expected handoff event")
            return
        }
        XCTAssertEqual(event.handoff.id, "handoff-1")
        XCTAssertEqual(event.artifactID, "artifact-1")
        XCTAssertEqual(event.handoff.sourcePersona, "planner")
        XCTAssertEqual(event.handoff.targetLabel, "Reviewer")
        XCTAssertEqual(event.handoff.task, "Review parser changes")
        XCTAssertEqual(store.count, 1)
        guard case .handoffEvent(let stored)? = store.entries.first else {
            XCTFail("expected stored handoff event")
            return
        }
        XCTAssertEqual(stored.handoff.id, "handoff-1")
    }

    func testTypedUpdatesDoNotEnterTheRawRouter() throws {
        let (router, store) = makeRouter()
        for fixture in TypedSessionUpdateTests.fixtures {
            XCTAssertNil(router.route(updateType: fixture.kind, envelope: fixture.update))
        }
        XCTAssertEqual(store.count, 0)
    }

    func testHandoffUpdateRedactsSecretsInSummaries() {
        let (_, store) = makeRouter()
        let event = HandoffEventEntry(
            handoff: AgentHandoffArtifact(
                id: "handoff-secret",
                sourcePersona: "planner",
                target: AgentHandoffTarget(kind: "human", id: "reviewer", label: "Reviewer", uri: nil),
                task: "Check token sk-testsecret0123456789abcd",
                reason: "The gho_testsecret0123456789abcdefghijklmnop token leaked",
                evidenceRefs: [
                    AgentHandoffEvidenceRef(label: "log sk-testsecret0123456789abcd")
                ]
            )
        )

        store.apply(.appendHandoffEvent(event))

        let stored = try? XCTUnwrap(store.entries.first)
        if case .handoffEvent(let entry)? = stored {
            XCTAssertTrue(entry.handoff.transcriptSummary.contains("[redacted]"))
            XCTAssertFalse(entry.handoff.transcriptSummary.contains("sk-testsecret"))
            XCTAssertFalse(entry.handoff.evidenceRefs[0].displayText.contains("sk-testsecret"))
        } else {
            XCTFail("expected handoff event")
        }
    }

    // MARK: - Multiple concurrent tool calls

    func testMultipleConcurrentToolCallsAreIndependent() {
        let (router, store) = makeRouter()

        router.route(updateType: "tool_call",
                     envelope: toolCall(id: "a", name: "read_a"))
        router.route(updateType: "tool_call",
                     envelope: toolCall(id: "b", name: "read_b"))

        router.route(updateType: "tool_call_update",
                     envelope: toolCallUpdate(id: "a", status: "completed"))
        router.route(updateType: "tool_call_update",
                     envelope: toolCallUpdate(id: "b", status: "in_progress"))

        XCTAssertEqual(store.toolCall(for: "a")?.lifecycle, .completed)
        XCTAssertEqual(store.toolCall(for: "b")?.lifecycle, .executing)
        XCTAssertEqual(store.count, 2)
    }

    // MARK: - AsyncStream subscriber receives events

    func testSubscriberReceivesToolCallEvents() async {
        let (router, store) = makeRouter()
        let events = MutexBox(initialState: [TranscriptStoreEvent]())
        let stream = store.subscribe()

        let task = Task {
            for await event in stream {
                let count = events.withLock { collected -> Int in
                    collected.append(event)
                    return collected.count
                }
                if count >= 2 { break }
            }
        }

        router.route(updateType: "tool_call",
                     envelope: toolCall(id: "sub-1", name: "search"))
        router.route(updateType: "tool_call_update",
                     envelope: toolCallUpdate(id: "sub-1", status: "in_progress"))

        await task.value

        let collected = events.withLock { $0 }
        XCTAssertEqual(collected.count, 2)
        if case .appended(let entry) = collected[0], case .toolCall(let tc) = entry {
            XCTAssertEqual(tc.id, "sub-1")
            XCTAssertEqual(tc.lifecycle, .pendingExecution)
        } else {
            XCTFail("expected .appended(.toolCall) for first event, got \(collected[0])")
        }
        if case .updated(_, let entry) = collected[1], case .toolCall(let tc) = entry {
            XCTAssertEqual(tc.lifecycle, .executing)
        } else {
            XCTFail("expected .updated(.toolCall) for second event, got \(collected[1])")
        }
    }

    func testSubscriberReceivesHandoffEvent() async {
        let (router, store) = makeRouter()
        let stream = store.subscribe()

        let task = Task<TranscriptStoreEvent?, Never> {
            for await event in stream {
                return event
            }
            return nil
        }

        router.routeTypedFixture(updateType: "handoff", envelope: handoffEnvelope(
            handoffID: "handoff-sub",
            artifactID: "artifact-sub",
            task: "Inspect result",
            reason: "Blocked on review"
        ))

        let event = await task.value
        guard case .appended(let entry)? = event,
              case .handoffEvent(let handoffEvent) = entry else {
            XCTFail("expected appended handoff event")
            return
        }
        XCTAssertEqual(handoffEvent.handoff.id, "handoff-sub")
    }

    private func handoffEnvelope(
        handoffID: String,
        artifactID: String,
        task: String,
        reason: String
    ) -> [String: ACPValue] {
        [
            "_meta": .object([
                "harn": .object([
                    "handoffId": .string(handoffID),
                    "artifactId": .string(artifactID),
                    "handoff": .object([
                        "_type": .string("handoff_artifact"),
                        "kind": .string("handoff"),
                        "source_persona": .string("planner"),
                        "target_persona_or_human": .object([
                            "kind": .string("human"),
                            "id": .string("reviewer"),
                            "label": .string("Reviewer")
                        ]),
                        "task": .string(task),
                        "reason": .string(reason),
                        "evidence_refs": .array([
                            .object([
                                "label": .string("diff"),
                                "path": .string("Sources/Parser.swift")
                            ])
                        ]),
                        "open_questions": .array([.string("Is this migration acceptable?")]),
                        "allowed_side_effects": .array([.string("read"), .string("comment")]),
                        "receipt_links": .array([
                            .object([
                                "kind": .string("run_receipt"),
                                "run_id": .string("run-1"),
                                "status": .string("blocked")
                            ])
                        ])
                    ])
                ])
            ])
        ]
    }

}
