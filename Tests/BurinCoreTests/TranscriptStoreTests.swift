//
//  TranscriptStoreTests.swift
//  BurinCoreTests
//
//  Verifies the canonical transcript model + store from the
//  canonical transcript design: every lifecycle
//  transition, every out-of-order edge case, the AsyncStream subscriber
//  surface, and the Codable round-trip on the wire-shaped enums
//  (`ACPToolExecutor`, `ToolCallError.Category`).
//

import XCTest
@testable import BurinCore

#if canImport(Combine)
import Combine
#endif

final class TranscriptStoreTests: XCTestCase {

    #if canImport(Combine)
    func testBackgroundStreamingBurstPublishesOnceOnMainQueue() {
        let store = TranscriptStore()
        let assistantID = UUID()
        let published = expectation(description: "coalesced main-queue publication")
        let completedBurst = DispatchSemaphore(value: 0)
        var publicationCount = 0
        let observation = store.objectWillChange.sink {
            XCTAssertTrue(Thread.isMainThread)
            publicationCount += 1
            published.fulfill()
        }

        DispatchQueue.global().async {
            store.apply(.beginAssistantText(id: assistantID, initial: "", createdAt: Date()))
            for _ in 0..<4_000 {
                store.apply(.appendAssistantText(id: assistantID, delta: "x"))
            }
            completedBurst.signal()
        }
        XCTAssertEqual(completedBurst.wait(timeout: .now() + 2), .success)
        wait(for: [published], timeout: 2)

        XCTAssertEqual(publicationCount, 1)
        guard case .assistantText(let entry) = store.entries.first else {
            return XCTFail("expected assistant text")
        }
        XCTAssertEqual(entry.text.count, 4_000)
        withExtendedLifetime(observation) {}
    }
    #endif

    // MARK: - User / assistant text streaming

    func testAppendUserMessageProducesUserEntry() {
        let store = TranscriptStore()
        let id = UUID()
        let when = Date(timeIntervalSince1970: 1_000_000)

        store.apply(.appendUserMessage(id: id, text: "hello", createdAt: when))

        XCTAssertEqual(store.count, 1)
        guard case .userMessage(let entry) = store.entries[0] else {
            return XCTFail("expected .userMessage")
        }
        XCTAssertEqual(entry.id, id)
        XCTAssertEqual(entry.text, "hello")
        XCTAssertEqual(entry.createdAt, when)
        XCTAssertEqual(store.entries[0].id, "user:\(id.uuidString)")
    }

    func testAssistantTextStreamingAppendsAndFinalizes() {
        let store = TranscriptStore()
        let id = UUID()

        store.apply(.beginAssistantText(id: id, initial: "Hi", createdAt: Date()))
        store.apply(.appendAssistantText(id: id, delta: ", "))
        store.apply(.appendAssistantText(id: id, delta: "world"))

        guard case .assistantText(let mid) = store.entries[0] else {
            return XCTFail("expected .assistantText")
        }
        XCTAssertEqual(mid.text, "Hi, world")
        XCTAssertTrue(mid.isStreaming)

        store.apply(.finishAssistantText(id: id))

        guard case .assistantText(let done) = store.entries[0] else {
            return XCTFail("expected .assistantText after finalize")
        }
        XCTAssertFalse(done.isStreaming)
        XCTAssertEqual(done.text, "Hi, world")
    }

    func testAppendAssistantTextWithUnknownIdIsNoOp() {
        let store = TranscriptStore()
        store.apply(.appendAssistantText(id: UUID(), delta: "ghost"))
        XCTAssertEqual(store.count, 0)
    }

    func testThinkingStreamingAppendsAndFinalizes() {
        let store = TranscriptStore()
        let id = UUID()

        store.apply(.beginThinking(id: id, initial: "Considering", createdAt: Date()))
        store.apply(.appendThinking(id: id, delta: " options"))

        guard case .thinking(let mid) = store.entries[0] else {
            return XCTFail("expected .thinking")
        }
        XCTAssertEqual(mid.text, "Considering options")
        XCTAssertTrue(mid.isStreaming)

        store.apply(.finishThinking(id: id))

        guard case .thinking(let done) = store.entries[0] else {
            return XCTFail("expected .thinking after finalize")
        }
        XCTAssertFalse(done.isStreaming)
    }

    // MARK: - Tool-call lifecycle (happy path)

    func testToolCallParsingThroughCompleted() {
        let store = TranscriptStore()
        let toolCallId = "tc-1"
        let started = Date(timeIntervalSince1970: 2_000_000)
        let ended = started.addingTimeInterval(0.5)

        store.apply(.beginToolCall(
            toolCallId: toolCallId,
            name: "edit",
            kind: .edit,
            lifecycle: .parsing,
            startedAt: started
        ))
        store.apply(.updateToolCall(toolCallId: toolCallId, patch: ToolCallPatch(rawInputPartial: "{\"path\":\"f")))
        store.apply(.updateToolCall(
            toolCallId: toolCallId,
            patch: ToolCallPatch(
                lifecycle: .pendingExecution,
                rawInput: .object(["path": .string("foo.swift")]),
                clearRawInputPartial: true
            )
        ))
        store.apply(.updateToolCall(
            toolCallId: toolCallId,
            patch: ToolCallPatch(
                executor: .hostBridge,
                lifecycle: .executing
            )
        ))
        store.apply(.finishToolCall(toolCallId: toolCallId, lifecycle: .completed, endedAt: ended))
        store.apply(.updateToolCall(
            toolCallId: toolCallId,
            patch: ToolCallPatch(
                rawOutput: .object(["ok": .bool(true)]),
                totalDurationMs: 480,
                executionDurationMs: 410
            )
        ))

        guard let entry = store.toolCall(for: toolCallId) else {
            return XCTFail("expected tool call entry")
        }
        XCTAssertEqual(entry.lifecycle, .completed)
        XCTAssertEqual(entry.kind, .edit)
        XCTAssertEqual(entry.executor, .hostBridge)
        XCTAssertEqual(entry.rawInput, .object(["path": .string("foo.swift")]))
        XCTAssertNil(entry.rawInputPartial, "partial buffer should be cleared after parse → execute transition")
        XCTAssertEqual(entry.rawOutput, .object(["ok": .bool(true)]))
        XCTAssertEqual(entry.totalDurationMs, 480)
        XCTAssertEqual(entry.executionDurationMs, 410)
        XCTAssertEqual(entry.endedAt, ended)
        XCTAssertNil(entry.error)
    }

    func testToolCallFailureCarriesCategorizedError() {
        let store = TranscriptStore()
        let id = "tc-fail"
        store.apply(.beginToolCall(toolCallId: id, name: "run", kind: .execute, lifecycle: .executing, startedAt: Date()))
        store.apply(.updateToolCall(
            toolCallId: id,
            patch: ToolCallPatch(error: ToolCallError(category: .timeout, message: "exceeded 30s"))
        ))
        store.apply(.finishToolCall(toolCallId: id, lifecycle: .failed, endedAt: Date()))

        guard let entry = store.toolCall(for: id) else { return XCTFail("missing entry") }
        XCTAssertEqual(entry.lifecycle, .failed)
        XCTAssertEqual(entry.error?.category, .timeout)
        XCTAssertEqual(entry.error?.message, "exceeded 30s")
    }

    /// Harn re-announced `run` calls with empty input for a beta tester;
    /// the twin must not erase the command the row is labelled with.
    func testEmptyInputUpdateKeepsKnownArguments() {
        let store = TranscriptStore()
        let id = "tc-twin"
        let argv: ACPValue = .object(["argv": .array([.string("wc"), .string("-c")])])
        store.apply(.beginToolCall(toolCallId: id, name: "run", kind: .execute, lifecycle: .executing, startedAt: Date()))
        store.apply(.updateToolCall(toolCallId: id, patch: ToolCallPatch(rawInput: argv)))
        store.apply(.updateToolCall(toolCallId: id, patch: ToolCallPatch(rawInput: .object([:]))))
        store.apply(.updateToolCall(toolCallId: id, patch: ToolCallPatch(rawInput: .null)))
        XCTAssertEqual(store.toolCall(for: id)?.rawInput, argv)
    }

    func testToolCallParseAbortedTerminalState() {
        let store = TranscriptStore()
        let id = "tc-abort"
        store.apply(.beginToolCall(toolCallId: id, name: "edit", kind: nil, lifecycle: .parsing, startedAt: Date()))
        store.apply(.updateToolCall(toolCallId: id, patch: ToolCallPatch(rawInputPartial: "{\"path\":\"")))
        store.apply(.finishToolCall(toolCallId: id, lifecycle: .parseAborted, endedAt: Date()))

        guard let entry = store.toolCall(for: id) else { return XCTFail("missing entry") }
        XCTAssertEqual(entry.lifecycle, .parseAborted)
        XCTAssertTrue(entry.lifecycle.isTerminal)
        XCTAssertNil(entry.rawInputPartial)
        XCTAssertNil(entry.rawInput)
    }

    // MARK: - Out-of-order events

    func testUpdateBeforeBeginAutoCreatesPlaceholder() {
        let store = TranscriptStore()
        let id = "tc-ooo"

        store.apply(.updateToolCall(
            toolCallId: id,
            patch: ToolCallPatch(
                lifecycle: .executing,
                rawInputPartial: "partial"
            )
        ))

        guard let placeholder = store.toolCall(for: id) else {
            return XCTFail("placeholder should be auto-created")
        }
        XCTAssertEqual(placeholder.id, id)
        XCTAssertEqual(placeholder.name, id, "placeholder uses toolCallId as fallback name")
        XCTAssertEqual(placeholder.lifecycle, .executing)
        XCTAssertEqual(placeholder.rawInputPartial, "partial")
    }

    func testBeginAfterUpdatePromotesPlaceholderInPlace() {
        let store = TranscriptStore()
        let id = "tc-ooo2"

        store.apply(.updateToolCall(
            toolCallId: id,
            patch: ToolCallPatch(rawInputPartial: "{\"path\":\"x")
        ))
        XCTAssertEqual(store.count, 1, "placeholder created")

        store.apply(.beginToolCall(
            toolCallId: id,
            name: "read",
            kind: .read,
            lifecycle: .parsing,
            startedAt: Date()
        ))

        XCTAssertEqual(store.count, 1, "begin should promote placeholder, not insert a new row")
        guard let entry = store.toolCall(for: id) else { return XCTFail("missing entry") }
        XCTAssertEqual(entry.name, "read")
        XCTAssertEqual(entry.kind, .read)
        XCTAssertEqual(entry.rawInputPartial, "{\"path\":\"x", "partial buffer preserved across promotion")
    }

    func testBeginDoesNotRegressFurtherAlongLifecycle() {
        let store = TranscriptStore()
        let id = "tc-regress"
        store.apply(.updateToolCall(
            toolCallId: id,
            patch: ToolCallPatch(lifecycle: .completed)
        ))
        store.apply(.beginToolCall(
            toolCallId: id,
            name: "read",
            kind: .read,
            lifecycle: .parsing,
            startedAt: Date()
        ))

        guard let entry = store.toolCall(for: id) else { return XCTFail("missing entry") }
        XCTAssertEqual(entry.lifecycle, .completed, "begin must not regress an already-terminal entry")
    }

    func testFinishBeforeBeginAutoCreates() {
        let store = TranscriptStore()
        let id = "tc-finish-only"
        store.apply(.finishToolCall(toolCallId: id, lifecycle: .failed, endedAt: Date()))

        guard let entry = store.toolCall(for: id) else { return XCTFail("placeholder should exist") }
        XCTAssertEqual(entry.lifecycle, .failed)
        XCTAssertNotNil(entry.endedAt)
    }

    // MARK: - Subagent suspension lifecycle

    func testSubagentSuspensionUpsertPatchesExistingRow() {
        let store = TranscriptStore()
        let started = Date(timeIntervalSince1970: 1_000)
        let updated = Date(timeIntervalSince1970: 1_120)
        let conditions: ACPValue = .object([
            "trigger": .object([
                "provider": .string("github"),
                "kind": .string("pull_request"),
                "number": .int(941)
            ])
        ])

        store.apply(.upsertSubagentSuspension(SubagentSuspensionEntry(
            handle: "worker-123456",
            sessionId: "child-session",
            workerName: "reviewer",
            reason: "waiting for PR checks",
            conditions: conditions,
            status: "suspended",
            state: .parked,
            createdAt: started,
            updatedAt: started
        )))
        store.apply(.upsertSubagentSuspension(SubagentSuspensionEntry(
            handle: "worker-123456",
            reason: "",
            status: "running",
            state: .resumed,
            createdAt: updated,
            updatedAt: updated
        )))

        XCTAssertEqual(store.count, 1)
        guard let entry = store.subagentSuspension(for: "worker-123456") else {
            return XCTFail("expected subagent suspension")
        }
        XCTAssertEqual(entry.state, .resumed)
        XCTAssertEqual(entry.reason, "waiting for PR checks")
        XCTAssertEqual(entry.conditions, conditions)
        XCTAssertEqual(entry.createdAt, started)
        XCTAssertEqual(entry.updatedAt, updated)
    }

    func testSubagentSuspensionRemoveDeletesRowAndKeepsIndexValid() {
        let store = TranscriptStore()
        store.apply(.upsertSubagentSuspension(SubagentSuspensionEntry(
            handle: "worker-a",
            reason: "a",
            state: .suspended
        )))
        store.apply(.upsertSubagentSuspension(SubagentSuspensionEntry(
            handle: "worker-b",
            reason: "b",
            state: .suspended
        )))

        store.apply(.removeSubagentSuspension(handle: "worker-a"))

        XCTAssertNil(store.subagentSuspension(for: "worker-a"))
        XCTAssertEqual(store.subagentSuspension(for: "worker-b")?.reason, "b")
        XCTAssertEqual(store.count, 1)
    }

    // MARK: - Patch semantics

    func testPatchClearFlagsEraseFields() {
        let store = TranscriptStore()
        let id = "tc-clear"
        store.apply(.beginToolCall(toolCallId: id, name: "x", kind: nil, lifecycle: .parsing, startedAt: Date()))
        store.apply(.updateToolCall(
            toolCallId: id,
            patch: ToolCallPatch(
                rawInputPartial: "buf",
                error: ToolCallError(category: .schemaValidation, message: "bad")
            )
        ))
        store.apply(.updateToolCall(
            toolCallId: id,
            patch: ToolCallPatch(clearRawInputPartial: true, clearError: true)
        ))

        guard let entry = store.toolCall(for: id) else { return XCTFail("missing") }
        XCTAssertNil(entry.rawInputPartial)
        XCTAssertNil(entry.error)
    }

    func testPatchOnlyOverwritesNonNilFields() {
        let store = TranscriptStore()
        let id = "tc-name"
        store.apply(.beginToolCall(toolCallId: id, name: "edit", kind: .edit, lifecycle: .executing, startedAt: Date()))
        store.apply(.updateToolCall(
            toolCallId: id,
            patch: ToolCallPatch(executor: .mcpServer(name: "linear"))
        ))

        guard let entry = store.toolCall(for: id) else { return XCTFail("missing") }
        XCTAssertEqual(entry.name, "edit", "name unchanged when patch.name is nil")
        XCTAssertEqual(entry.kind, .edit, "kind unchanged when patch.kind is nil")
        XCTAssertEqual(entry.executor, .mcpServer(name: "linear"))
    }

    // MARK: - Multiple concurrent tool calls

    func testMultipleToolCallsPreserveInsertionOrder() {
        let store = TranscriptStore()
        store.apply(.beginToolCall(toolCallId: "a", name: "search", kind: .search, lifecycle: .executing, startedAt: Date()))
        store.apply(.beginToolCall(toolCallId: "b", name: "edit", kind: .edit, lifecycle: .executing, startedAt: Date()))
        store.apply(.beginToolCall(toolCallId: "c", name: "read", kind: .read, lifecycle: .executing, startedAt: Date()))

        store.apply(.finishToolCall(toolCallId: "b", lifecycle: .completed, endedAt: Date()))

        XCTAssertEqual(store.count, 3)
        let ids = store.entries.compactMap { entry -> String? in
            guard case .toolCall(let tool) = entry else { return nil }
            return tool.id
        }
        XCTAssertEqual(ids, ["a", "b", "c"], "finishing b in the middle must not reorder")
    }

    // MARK: - Mixed text + tool ordering

    func testTextAndToolEntriesInterleaveInOrder() {
        let store = TranscriptStore()
        let userId = UUID()
        let asstId = UUID()
        store.apply(.appendUserMessage(id: userId, text: "do it", createdAt: Date()))
        store.apply(.beginAssistantText(id: asstId, initial: "Sure", createdAt: Date()))
        store.apply(.beginToolCall(toolCallId: "t1", name: "edit", kind: .edit, lifecycle: .executing, startedAt: Date()))
        store.apply(.appendAssistantText(id: asstId, delta: ", working on it"))

        XCTAssertEqual(store.count, 3)

        let kinds = store.entries.map { entry -> String in
            switch entry {
            case .userMessage: return "user"
            case .assistantText: return "asst"
            case .toolCall: return "tool"
            default: return "other"
            }
        }
        XCTAssertEqual(kinds, ["user", "asst", "tool"])

        guard case .assistantText(let asst) = store.entries[1] else {
            return XCTFail("expected .assistantText at idx 1")
        }
        XCTAssertEqual(asst.text, "Sure, working on it")
    }

    // MARK: - Clear

    func testClearRemovesAllEntriesAndIndices() {
        let store = TranscriptStore()
        store.apply(.beginToolCall(toolCallId: "a", name: "read", kind: .read, lifecycle: .executing, startedAt: Date()))
        store.apply(.appendUserMessage(id: UUID(), text: "x", createdAt: Date()))
        store.apply(.clear)

        XCTAssertEqual(store.count, 0)
        XCTAssertNil(store.toolCall(for: "a"))
        // After clear, an upsert should land in a fresh row (not bound to the old index).
        store.apply(.updateToolCall(toolCallId: "a", patch: ToolCallPatch(name: "read")))
        XCTAssertEqual(store.count, 1)
    }

    // MARK: - Lookup helpers

    func testEntryLookupReturnsNilForUnknownId() {
        let store = TranscriptStore()
        XCTAssertNil(store.entry(for: "tool:nope"))
        XCTAssertNil(store.toolCall(for: "nope"))
    }

    // MARK: - AsyncStream subscriber

    func testSubscribeReceivesAppendedAndUpdatedEvents() async {
        let store = TranscriptStore()
        let stream = store.subscribe()
        var iterator = stream.makeAsyncIterator()

        let id = UUID()
        store.apply(.beginAssistantText(id: id, initial: "A", createdAt: Date()))
        store.apply(.appendAssistantText(id: id, delta: "B"))
        store.apply(.finishAssistantText(id: id))

        let first = await iterator.next()
        let second = await iterator.next()
        let third = await iterator.next()

        guard case .appended(let appended) = first else { return XCTFail("expected appended") }
        XCTAssertEqual(appended.id, "asst:\(id.uuidString)")

        guard case .updated(let updatedId, let entry2) = second else { return XCTFail("expected updated") }
        XCTAssertEqual(updatedId, "asst:\(id.uuidString)")
        if case .assistantText(let asst) = entry2 {
            XCTAssertEqual(asst.text, "AB")
            XCTAssertTrue(asst.isStreaming)
        } else {
            XCTFail("expected assistantText payload")
        }

        guard case .updated(_, let entry3) = third else { return XCTFail("expected updated") }
        if case .assistantText(let asst) = entry3 {
            XCTAssertFalse(asst.isStreaming)
        } else {
            XCTFail("expected assistantText payload")
        }
    }

    func testSubscribeReceivesClearEvent() async {
        let store = TranscriptStore()
        let stream = store.subscribe()
        var iterator = stream.makeAsyncIterator()

        store.apply(.appendUserMessage(id: UUID(), text: "hi", createdAt: Date()))
        store.apply(.clear)

        _ = await iterator.next()  // appended
        guard case .cleared = await iterator.next() else {
            return XCTFail("expected cleared event")
        }
    }

    func testMultipleSubscribersAllReceiveEvents() async {
        let store = TranscriptStore()
        let s1 = store.subscribe()
        let s2 = store.subscribe()
        var i1 = s1.makeAsyncIterator()
        var i2 = s2.makeAsyncIterator()

        store.apply(.appendUserMessage(id: UUID(), text: "ping", createdAt: Date()))

        let e1 = await i1.next()
        let e2 = await i2.next()
        guard case .appended = e1, case .appended = e2 else {
            return XCTFail("each subscriber should get the appended event")
        }
    }

    func testSnapshotIsValueTypeIndependentOfFurtherMutations() {
        let store = TranscriptStore()
        store.apply(.appendUserMessage(id: UUID(), text: "first", createdAt: Date()))
        let snapshot = store.entries
        store.apply(.appendUserMessage(id: UUID(), text: "second", createdAt: Date()))

        XCTAssertEqual(snapshot.count, 1, "snapshot must not see later mutations")
        XCTAssertEqual(store.count, 2)
    }

    // MARK: - Codable round-trips for canonical wire enums

    func testACPToolExecutorEncodesSimpleVariantsAsString() throws {
        let cases: [(ACPToolExecutor, String)] = [
            (.harnBuiltin, "\"harn_builtin\""),
            (.hostBridge, "\"host_bridge\""),
            (.providerNative, "\"provider_native\"")
        ]
        for (value, expectedJSON) in cases {
            let data = try JSONEncoder().encode(value)
            XCTAssertEqual(String(bytes: data, encoding: .utf8)!, expectedJSON)
            let decoded = try JSONDecoder().decode(ACPToolExecutor.self, from: data)
            XCTAssertEqual(decoded, value)
        }
    }

    func testACPToolExecutorEncodesMcpServerAsObject() throws {
        let value = ACPToolExecutor.mcpServer(name: "linear")
        let data = try JSONEncoder().encode(value)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(object?["kind"] as? String, "mcp_server")
        XCTAssertEqual(object?["serverName"] as? String, "linear")

        let decoded = try JSONDecoder().decode(ACPToolExecutor.self, from: data)
        XCTAssertEqual(decoded, value)
    }

    func testACPToolExecutorDecodesUnknownStringAsForwardCompat() throws {
        let data = Data("\"future_executor\"".utf8)
        let decoded = try JSONDecoder().decode(ACPToolExecutor.self, from: data)
        XCTAssertEqual(decoded, .unknown("future_executor"))
        XCTAssertEqual(decoded.displayLabel, "future_executor")
    }

    func testToolCallErrorRawCategoryFallsBackToUnknown() {
        XCTAssertEqual(
            ToolCallError(rawCategory: "definitely_not_a_real_category", message: "x").category,
            .unknown
        )
        XCTAssertEqual(
            ToolCallError(rawCategory: "permission_denied", message: "x").category,
            .permissionDenied
        )
        XCTAssertEqual(
            ToolCallError(rawCategory: nil, message: "x").category,
            .unknown
        )
    }

    /// Every category Harn's vendored bindings declare must decode to itself.
    ///
    /// This is the regression the vocabulary lift fixes. `ToolCallError.Category`
    /// used to be a hand-maintained copy that had fallen three cases behind the
    /// generated enum, so `parse_aborted`, `resource_busy`, and
    /// `abandoned_at_loop_exit` arrived on the wire and decoded to `.unknown` —
    /// indistinguishable from a category Harn had not invented yet. Driving the
    /// assertion off `allCases` rather than a written-out list means this test
    /// covers whatever the next regenerated binding adds, instead of needing to
    /// be extended alongside it.
    func testEveryDeclaredCategoryDecodesToItself() {
        for category in ToolCallError.Category.allCases where category != .unknown {
            XCTAssertEqual(
                ToolCallError(rawCategory: category.rawValue, message: "x").category,
                category,
                "wire category '\(category.rawValue)' must not collapse to .unknown"
            )
        }
    }

    func testLifecycleIsTerminalFlag() {
        XCTAssertTrue(ToolCallLifecycle.completed.isTerminal)
        XCTAssertTrue(ToolCallLifecycle.failed.isTerminal)
        XCTAssertTrue(ToolCallLifecycle.parseAborted.isTerminal)
        XCTAssertFalse(ToolCallLifecycle.parsing.isTerminal)
        XCTAssertFalse(ToolCallLifecycle.pendingExecution.isTerminal)
        XCTAssertFalse(ToolCallLifecycle.executing.isTerminal)
    }
}

// MARK: - Tool call audit metadata + advanced event parsing (issue #592)

extension TranscriptStoreTests {
    func testToolCallAuditPatchMergesAcrossSequentialUpdates() {
        let store = TranscriptStore()
        let id = "tc-audit"
        store.apply(.beginToolCall(
            toolCallId: id, name: "search", kind: .search, lifecycle: .executing, startedAt: Date()
        ))
        // First audit (e.g. with_required_reason) lands the summary +
        // the originating layer.
        store.apply(.updateToolCall(
            toolCallId: id,
            patch: ToolCallPatch(audit: ToolCallAudit(
                summary: "looking for ServiceError",
                layers: ["with_required_reason"]
            ))
        ))
        // Second audit (e.g. with_consent) overrides nothing but adds
        // its own layer; the prior summary must survive.
        store.apply(.updateToolCall(
            toolCallId: id,
            patch: ToolCallPatch(audit: ToolCallAudit(
                consentDecision: "approved",
                layers: ["with_consent"]
            ))
        ))
        guard let entry = store.toolCall(for: id) else { return XCTFail("missing entry") }
        XCTAssertEqual(entry.audit?.summary, "looking for ServiceError")
        XCTAssertEqual(entry.audit?.consentDecision, "approved")
        XCTAssertEqual(entry.audit?.layers, ["with_required_reason", "with_consent"])
    }

    func testHarnAgentEventParsesToolCallAuditPayload() {
        let payload = ACPValue.object([
            "kind": .string("tool_call_audit"),
            "sessionId": .string("s1"),
            "toolCallId": .string("tc-1"),
            "toolName": .string("search"),
            "audit": .object([
                "summary": .string("look for the type"),
                "kind": .string("search"),
                "consent": .object(["decision": .string("approved")]),
                "layers": .array([
                    .object(["name": .string("with_required_reason")]),
                    .object(["name": .string("with_summary")])
                ])
            ])
        ])
        guard let event = HarnAgentEventParams(payload) else {
            return XCTFail("expected to parse tool_call_audit event")
        }
        XCTAssertEqual(event.kind, .toolCallAudit)
        guard let audit = event.toolCallAudit else { return XCTFail("missing audit payload") }
        XCTAssertEqual(audit.toolCallId, "tc-1")
        XCTAssertEqual(audit.toolName, "search")
        XCTAssertEqual(audit.summary, "look for the type")
        XCTAssertEqual(audit.kind, "search")
        XCTAssertEqual(audit.consentDecision, "approved")
        XCTAssertEqual(audit.layers, ["with_required_reason", "with_summary"])
        XCTAssertEqual(event.displayTitle, "search: look for the type")
        // Audit events should not surface as a system banner — they
        // ride alongside the tool-call row instead.
        XCTAssertNil(event.bannerMessage)
    }

    func testHarnWorkspaceAnchorChangeParsesAnchorChangedPayload() {
        let payload = ACPValue.object([
            "kind": .string("anchor_changed"),
            "sessionId": .string("session-1"),
            "previous": .object([
                "primary": .string("/tmp/old")
            ]),
            "current": .object([
                "primary": .string("/tmp/new"),
                "additional_roots": .array([
                    .object([
                        "path": .string("/tmp/lib"),
                        "mount_mode": .string("sandboxed"),
                        "mounted_at": .string("2026-05-25T10:11:12Z")
                    ])
                ]),
                "anchored_at": .string("2026-05-25T10:12:13Z")
            ]),
            "carryTranscript": .bool(true),
            "compacted": .bool(false),
            "reason": .string("fixture")
        ])

        guard let event = HarnAgentEventParams(payload), let change = HarnWorkspaceAnchorChange(event) else {
            return XCTFail("expected to parse anchor_changed event")
        }
        XCTAssertEqual(change.sessionId, "session-1")
        XCTAssertEqual(change.previous?.primary, "/tmp/old")
        XCTAssertEqual(change.current.primary, "/tmp/new")
        XCTAssertEqual(change.current.additionalRoots.count, 1)
        XCTAssertEqual(change.current.additionalRoots[0].path, "/tmp/lib")
        XCTAssertEqual(change.current.additionalRoots[0].mountMode, "sandboxed")
        XCTAssertEqual(change.current.additionalRoots[0].mountedAt, "2026-05-25T10:11:12Z")
        XCTAssertEqual(change.current.anchoredAt, "2026-05-25T10:12:13Z")
        XCTAssertTrue(change.carryTranscript)
        XCTAssertFalse(change.compacted)
        XCTAssertEqual(change.reason, "fixture")
    }

    func testCompositionRunEventsMergeIntoOneTranscriptEntry() {
        let store = TranscriptStore()
        let start = CompositionRunEntry(
            runID: "cmp-1",
            language: "harn",
            snippetHash: "sha256:abcdef1234567890",
            bindingManifestHash: "sha256:manifest",
            requestedSideEffectCeiling: "read_only"
        )
        let childCall = CompositionRunEntry(
            runID: "cmp-1",
            children: [
                CompositionChildOperationEntry(
                    runID: "cmp-1",
                    toolCallID: "tool-cmp-1",
                    toolName: "tool.search",
                    operationIndex: 0,
                    annotationKind: .search,
                    requestedSideEffectLevel: "read_only",
                    rawInput: .object(["query": .string("agent_events")])
                )
            ]
        )
        let childResult = CompositionRunEntry(
            runID: "cmp-1",
            children: [
                CompositionChildOperationEntry(
                    runID: "cmp-1",
                    toolCallID: "tool-cmp-1",
                    toolName: "tool.search",
                    operationIndex: 0,
                    status: "completed",
                    rawOutput: .object(["count": .int(1)]),
                    durationMs: 11
                )
            ]
        )
        let finish = CompositionRunEntry(
            runID: "cmp-1",
            status: .completed,
            stdout: "2 files scanned",
            result: .object(["matches": .array([.string("crates/harn-vm/src/lib.rs")])]),
            durationMs: 18
        )

        store.apply(.upsertCompositionRun(start))
        store.apply(.upsertCompositionRun(childCall))
        store.apply(.upsertCompositionRun(childResult))
        store.apply(.upsertCompositionRun(finish))

        XCTAssertEqual(store.count, 1)
        guard let run = store.compositionRun(for: "cmp-1") else {
            return XCTFail("missing composition run")
        }
        XCTAssertEqual(run.language, "harn")
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(run.stdout, "2 files scanned")
        XCTAssertEqual(run.durationMs, 18)
        XCTAssertEqual(run.children.count, 1)
        XCTAssertEqual(run.children[0].annotationKind, .search)
        XCTAssertEqual(run.children[0].status, "completed")
        XCTAssertEqual(run.children[0].rawInput, .object(["query": .string("agent_events")]))
    }

    func testHarnAgentEventParsesCompositionPayload() {
        let payload = ACPValue.object([
            "kind": .string("composition_child_result"),
            "sessionId": .string("s1"),
            "runId": .string("cmp-1"),
            "toolCallId": .string("tool-cmp-1"),
            "toolName": .string("tool.search"),
            "operationIndex": .int(0),
            "status": .string("completed"),
            "rawOutput": .object(["count": .int(1)]),
            "error": .null,
            "errorCategory": .null,
            "executor": .string("harn_builtin"),
            "durationMs": .int(11),
            "executionDurationMs": .int(9)
        ])
        guard let event = HarnAgentEventParams(payload) else {
            return XCTFail("expected to parse composition event")
        }
        XCTAssertEqual(event.kind, .compositionChildResult)
        guard let run = event.compositionRunEntry else {
            return XCTFail("missing composition run entry")
        }
        XCTAssertEqual(run.runID, "cmp-1")
        XCTAssertEqual(run.children.count, 1)
        XCTAssertEqual(run.children[0].toolName, "tool.search")
        XCTAssertEqual(run.children[0].executor, .harnBuiltin)
        XCTAssertEqual(run.children[0].durationMs, 11)
    }

    func testHarnAgentEventParsesBudgetCircuitBreakerPayload() {
        let payload = ACPValue.object([
            "kind": .string("budget_circuit_breaker"),
            "sessionId": .string("s1"),
            "breakerKind": .string("consecutive_failures"),
            "consecutiveCount": .int(3),
            "pausedForMs": .int(2_000)
        ])
        guard let event = HarnAgentEventParams(payload) else {
            return XCTFail("expected to parse budget_circuit_breaker event")
        }
        XCTAssertEqual(event.kind, .budgetCircuitBreaker)
        XCTAssertFalse(event.displayTitle.isEmpty)
        XCTAssertNotNil(event.bannerMessage)
        XCTAssertEqual(event.metadata["breakerKind"]?.stringValue, "consecutive_failures")
        XCTAssertEqual(event.metadata["consecutiveCount"]?.intValue, 3)
    }

    func testHarnAgentEventParsesLoopStuckActionPayload() {
        let escalation = ACPValue.object([
            "kind": .string("loop_stuck"),
            "sessionId": .string("s1"),
            "action": .string("escalate"),
            "terminal": .bool(false),
            "pattern": .string("stuck_ripcord"),
            "message": .string("same failure signature persisted")
        ])
        guard let escalationEvent = HarnAgentEventParams(escalation) else {
            return XCTFail("expected to parse loop_stuck escalation event")
        }
        XCTAssertEqual(escalationEvent.kind, .loopStuck)
        XCTAssertEqual(escalationEvent.action, "escalate")
        XCTAssertFalse(escalationEvent.terminal)
        XCTAssertFalse(escalationEvent.displayTitle.isEmpty)
        XCTAssertTrue(escalationEvent.bannerMessage?.contains("same failure signature persisted") ?? false)

        let handoff = ACPValue.object([
            "kind": .string("loop_stuck"),
            "sessionId": .string("s1"),
            "action": .string("handoff"),
            "terminal": .bool(true),
            "pattern": .string("no_progress_terminator"),
            "message": .string("repeated verify failure")
        ])
        guard let handoffEvent = HarnAgentEventParams(handoff) else {
            return XCTFail("expected to parse loop_stuck handoff event")
        }
        XCTAssertEqual(handoffEvent.action, "handoff")
        XCTAssertTrue(handoffEvent.terminal)
        XCTAssertFalse(handoffEvent.displayTitle.isEmpty)
        XCTAssertEqual(handoffEvent.traceMetadata["action"] as? String, "handoff")
        XCTAssertEqual(handoffEvent.traceMetadata["terminal"] as? Bool, true)
        XCTAssertTrue(handoffEvent.bannerMessage?.contains("repeated verify failure") ?? false)
    }

    func testHarnAgentEventParsesReviewChangesetCheckpoint() {
        let params = ACPValue.object([
            "sessionId": .string("s1"),
            "kind": .string("typed_checkpoint"),
            "checkpoint": .object([
                    "schema": .string("harn.review_changeset.v1"),
                    "status": .string("complete"),
                    "counts": .object([
                        "files_structural": .int(1),
                        "files_reshaped_only": .int(2),
                        "files_degraded": .int(0),
                        "symbols_added": .int(0),
                        "symbols_removed": .int(0),
                        "symbols_moved": .int(0),
                        "symbols_renamed": .int(0),
                        "signatures_changed": .int(1),
                        "exported_signatures_changed": .int(1)
                    ]),
                    "changes": .array([
                        .object([
                            "kind": .string("signature_changed"),
                            "after": .object([
                                "name": .string("greet"),
                                "kind": .string("function"),
                                "path": .string("src/lib.rs"),
                                "line": .int(1),
                                "signature": .string("fn greet(name: String)"),
                                "exported": .bool(true)
                            ])
                        ])
                    ]),
                    "candidate_callers": .array([
                        .object([
                            "symbol_name": .string("greet"),
                            "relation": .string("CALLS"),
                            "match_kind": .string("name_matched_call"),
                            "precision": .string("heuristic"),
                            "callers": .array([.object(["path": .string("src/main.rs")])])
                        ])
                    ])
                ])
        ])
        let event = HarnAgentEventParams(params)
        XCTAssertEqual(event?.reviewChangeset?.counts.signaturesChanged, 1)
        XCTAssertEqual(event?.reviewChangeset?.counts.exportedSignaturesChanged, 1)
        XCTAssertEqual(event?.reviewChangeset?.changes.first?.after?.name, "greet")
        XCTAssertEqual(event?.reviewChangeset?.candidateCallers.first?.relation, "CALLS")
        XCTAssertEqual(event?.reviewChangeset?.candidateCallerCount, 1)
        XCTAssertEqual(event?.reviewChangeset?.candidateCallers.first?.callers.first?.path, "src/main.rs")
    }

    func testBoundaryFailureIsVisible() {
        let params = ACPValue.object([
            "kind": .string("boundary_failure"),
            "sessionId": .string("s1"),
            "boundary": .string("text_tool_call_parse"),
            "failureKind": .string("dropped_span"),
            "owner": .string("harn"),
            "detail": .string("the text tool-call parse boundary lost 1 span"),
            "droppedCount": .int(1),
            "droppedBytes": .int(42),
            "unreported": .bool(false)
        ])
        guard let event = HarnAgentEventParams(params) else {
            return XCTFail("expected to parse boundary_failure event")
        }

        XCTAssertEqual(event.kind, .boundaryFailure)
        XCTAssertFalse(event.displayTitle.isEmpty)
        XCTAssertTrue(event.bannerMessage?.contains("the text tool-call parse boundary lost 1 span") ?? false)
    }
}
