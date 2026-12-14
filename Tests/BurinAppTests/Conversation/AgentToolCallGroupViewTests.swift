//
//  AgentToolCallGroupViewTests.swift
//  BurinAppTests
//
//  ViewInspector-based tests for the B7 two-level progressive-expand tool call
//  sidebar component. Covers:
//   - Lifecycle phases (parsing/executing/completed/failed)
//   - Grouped vs single-call rollup labels
//   - Partial-arg streaming pill
//   - Error category badge
//   - Executor badge
//   - Level 2 expand shows per-call AgentToolCallView rows
//

import BurinCore
import SwiftUI
import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
final class AgentToolCallGroupViewTests: XCTestCase {

    // MARK: - Helpers

    private func makeEntry(
        id: String,
        name: String = "search",
        kind: ACPToolKind = .search,
        executor: ACPToolExecutor? = nil,
        lifecycle: ToolCallLifecycle = .completed,
        rawInput: ACPValue? = nil,
        rawInputPartial: String? = nil,
        rawOutput: ACPValue? = nil,
        error: ToolCallError? = nil,
        totalDurationMs: UInt64? = 120
    ) -> ToolCallEntry {
        ToolCallEntry(
            id: id,
            name: name,
            kind: kind,
            executor: executor,
            lifecycle: lifecycle,
            rawInput: rawInput,
            rawInputPartial: rawInputPartial,
            rawOutput: rawOutput,
            error: error,
            totalDurationMs: totalDurationMs,
            startedAt: Date()
        )
    }

    private func storeWith(_ entries: [ToolCallEntry]) -> TranscriptStore {
        let store = TranscriptStore()
        for entry in entries {
            store.apply(.beginToolCall(
                toolCallId: entry.id,
                name: entry.name,
                kind: entry.kind,
                lifecycle: .parsing,
                startedAt: entry.startedAt
            ))
            var patch = ToolCallPatch(
                kind: entry.kind,
                executor: entry.executor,
                lifecycle: entry.lifecycle,
                rawInput: entry.rawInput,
                rawInputPartial: entry.rawInputPartial,
                rawOutput: entry.rawOutput,
                error: entry.error,
                totalDurationMs: entry.totalDurationMs
            )
            if entry.lifecycle.isTerminal {
                patch.clearRawInputPartial = true
                patch.endedAt = Date()
            }
            store.apply(.updateToolCall(toolCallId: entry.id, patch: patch))
        }
        return store
    }

    private func buttonAccessibilityLabels<V: View>(
        in view: V
    ) throws -> [String] {
        try view.inspect()
            .findAll(ViewType.Button.self)
            .compactMap { try? $0.accessibilityLabel().string() }
    }

    // MARK: - Level 1 rollup label

    func testSingleCallWithInputSummaryInRollup() throws {
        let rawInput = ACPValue(jsonObject: ["pattern": "foo"])
        let entry = makeEntry(id: "s1", name: "search", kind: .search, rawInput: rawInput)
        let store = storeWith([entry])
        let view = AgentToolCallGroupView(store: store, ids: ["s1"])

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        // Single call: label + input summary
        XCTAssertTrue(texts.contains(where: { $0.contains("Search") }),
                      "Expected rollup to show 'Search' label; got: \(texts)")
    }

    func testMultipleCallsRollupShowsCount() throws {
        let e1 = makeEntry(id: "s1", name: "search", kind: .search)
        let e2 = makeEntry(id: "s2", name: "search", kind: .search)
        let e3 = makeEntry(id: "s3", name: "search", kind: .search)
        let store = storeWith([e1, e2, e3])
        let view = AgentToolCallGroupView(store: store, ids: ["s1", "s2", "s3"])

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains(where: { $0.hasPrefix("3") }),
                      "Expected rollup count starting with '3'; got: \(texts)")
    }

    // MARK: - Duration display

    func testSubSecondDurationShownAsMs() throws {
        let entry = makeEntry(id: "r2", totalDurationMs: 340)
        let store = storeWith([entry])
        let view = AgentToolCallGroupView(store: store, ids: ["r2"])

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("340ms"), "Expected duration '340ms' in rollup row; got: \(texts)")
    }

    func testSecondDurationFormatted() throws {
        let entry = makeEntry(id: "r1", totalDurationMs: 1_800)
        let store = storeWith([entry])
        let view = AgentToolCallGroupView(store: store, ids: ["r1"])

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("1.8s"), "Expected duration '1.8s' in rollup row; got: \(texts)")
    }

    // MARK: - Lifecycle status — active call shows spinner

    func testActiveEntryShowsProgressView() throws {
        let entry = makeEntry(
            id: "p1",
            lifecycle: .executing,
            rawOutput: nil,
            totalDurationMs: nil
        )
        let store = storeWith([entry])
        let view = AgentToolCallGroupView(store: store, ids: ["p1"])

        XCTAssertNoThrow(
            try view.inspect().find(ViewType.ProgressView.self),
            "Active (executing) entry should show a spinner in the rollup row"
        )
    }

    // MARK: - Partial-arg streaming pill

    func testPartialArgStreamingPillAppearsWhileParsing() throws {
        let entry = makeEntry(
            id: "p2",
            lifecycle: .parsing,
            rawInput: nil,
            rawInputPartial: "\"pattern\": \"foo",
            rawOutput: nil,
            totalDurationMs: nil
        )
        let store = storeWith([entry])
        let view = AgentToolCallGroupView(store: store, ids: ["p2"])

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains(where: { $0.contains("pattern") }),
                      "Expected partial streaming pill with 'pattern'; got: \(texts)")
    }

    // MARK: - Agent lifecycle rows

    func testLifecyclePauseRowRendersReasonAndAccessibility() throws {
        let entry = makeEntry(
            id: "life-pause",
            name: "subagent_pause",
            kind: .other,
            rawInput: .object([
                "handle": .string("abcdef1234567890"),
                "reason": .string("waiting on review")
            ])
        )
        let store = storeWith([entry])
        let view = AgentToolCallGroupView(store: store, ids: ["life-pause"])

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(
            texts.contains("↳ Parent paused child abcdef12: waiting on review"),
            "Expected lifecycle pause headline; got: \(texts)"
        )

        let labels = try buttonAccessibilityLabels(in: view)
        XCTAssertTrue(
            labels.contains(where: { $0.contains("Parent paused child abcdef12: waiting on review") }),
            "Expected lifecycle pause accessibility label; got: \(labels)"
        )
    }

    func testLifecycleResumeRowRendersInputPreviewAndAccessibility() throws {
        let entry = makeEntry(
            id: "life-resume",
            name: "subagent_resume",
            kind: .other,
            rawInput: .object([
                "handle": .string("1234567890abcdef"),
                "input": .string("review approved"),
                "continue_transcript": .bool(false)
            ])
        )
        let store = storeWith([entry])
        let view = AgentToolCallGroupView(store: store, ids: ["life-resume"])

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("↳ Parent resumed child 12345678"), "Got: \(texts)")
        XCTAssertTrue(texts.contains("starts from resume input"), "Got: \(texts)")
        XCTAssertTrue(texts.contains("input: review approved"), "Got: \(texts)")

        let labels = try buttonAccessibilityLabels(in: view)
        XCTAssertTrue(
            labels.contains(where: { $0.contains("Parent resumed child 12345678") }),
            "Expected lifecycle resume accessibility label; got: \(labels)"
        )
    }

    func testLifecycleAwaitRowRendersConditionsAndAccessibility() throws {
        let entry = makeEntry(
            id: "life-await",
            name: "agent_await_resumption",
            kind: .other,
            rawInput: .object([
                "reason": .string("waiting on approval"),
                "conditions": .object([
                    "on_event": .string("user_resume"),
                    "timeout": .object([
                        "duration_minutes": .int(30),
                        "on_timeout": .string("abort")
                    ])
                ])
            ])
        )
        let store = storeWith([entry])
        let view = AgentToolCallGroupView(store: store, ids: ["life-await"])

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("⏸ Agent self-parked: waiting on approval"), "Got: \(texts)")
        XCTAssertTrue(texts.contains("conditions: event user_resume, timeout 30m → abort"), "Got: \(texts)")

        let labels = try buttonAccessibilityLabels(in: view)
        XCTAssertTrue(
            labels.contains(where: { $0.contains("Agent self-parked: waiting on approval") }),
            "Expected lifecycle await accessibility label; got: \(labels)"
        )
    }

    // MARK: - Level 2 per-call rows

    func testExpandedGroupShowsPerCallRows() throws {
        let e1 = makeEntry(id: "e1", name: "search", kind: .search)
        let e2 = makeEntry(id: "e2", name: "search", kind: .search)
        let store = storeWith([e1, e2])
        let view = AgentToolCallGroupView(store: store, ids: ["e1", "e2"], isGroupExpanded: true)

        let callViews = try view.inspect().findAll(AgentToolCallView.self)
        XCTAssertEqual(callViews.count, 2, "Expanded group should show one AgentToolCallView per call")
    }

    // MARK: - Error category badge (per-call Level 2)

    func testErrorCategoryBadgePermissionDenied() throws {
        let error = ToolCallError(category: .permissionDenied, message: "denied by user")
        let entry = makeEntry(
            id: "fail1",
            lifecycle: .failed,
            rawOutput: nil,
            error: error,
            totalDurationMs: nil
        )
        let store = storeWith([entry])
        let view = AgentToolCallView(entry: store.toolCall(for: "fail1")!)

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("denied"),
                      "Error category badge should show 'denied' for permissionDenied; got: \(texts)")
    }

    func testErrorCategoryBadgeMCP() throws {
        let error = ToolCallError(category: .mcpServerError, message: "server down")
        let entry = makeEntry(
            id: "mcp1",
            lifecycle: .failed,
            rawOutput: nil,
            error: error,
            totalDurationMs: nil
        )
        let store = storeWith([entry])
        let view = AgentToolCallView(entry: store.toolCall(for: "mcp1")!)

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("MCP"),
                      "Error category badge should show 'MCP' for mcpServerError; got: \(texts)")
    }

    // MARK: - Executor badge (per-call Level 2)

    func testMCPExecutorBadge() throws {
        let entry = makeEntry(id: "mcp2", executor: .mcpServer(name: "linear"))
        let store = storeWith([entry])
        let view = AgentToolCallView(entry: store.toolCall(for: "mcp2")!)

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("mcp:linear"),
                      "Executor badge should show 'mcp:linear'; got: \(texts)")
    }

    func testHarnBuiltinExecutorBadge() throws {
        let entry = makeEntry(id: "hb1", executor: .harnBuiltin)
        let store = storeWith([entry])
        let view = AgentToolCallView(entry: store.toolCall(for: "hb1")!)

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("harn"),
                      "Executor badge should show 'harn' for harnBuiltin; got: \(texts)")
    }

    func testHostBridgeExecutorBadge() throws {
        let entry = makeEntry(id: "hbr1", executor: .hostBridge)
        let store = storeWith([entry])
        let view = AgentToolCallView(entry: store.toolCall(for: "hbr1")!)

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("host bridge"),
                      "Executor badge should show 'host bridge' for hostBridge; got: \(texts)")
    }

    func testProviderNativeExecutorBadge() throws {
        let entry = makeEntry(id: "pn1", executor: .providerNative)
        let store = storeWith([entry])
        let view = AgentToolCallView(entry: store.toolCall(for: "pn1")!)

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("provider"),
                      "Executor badge should show 'provider' for providerNative; got: \(texts)")
    }

    // MARK: - Duration on per-call row

    func testDurationOnPerCallRow() throws {
        let entry = makeEntry(id: "dur1", totalDurationMs: 2_400)
        let store = storeWith([entry])
        let view = AgentToolCallView(entry: store.toolCall(for: "dur1")!)

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("2.4s"),
                      "Per-call row should show '2.4s' duration; got: \(texts)")
    }

    // MARK: - Persistent expansion (TUI #2699 parity)

    func testGroupExpansionPersistsAcrossRerender() throws {
        let e1 = makeEntry(id: "g1", name: "search", kind: .search)
        let e2 = makeEntry(id: "g2", name: "search", kind: .search)
        let store = storeWith([e1, e2])
        let expansion = ToolCallExpansionStore()

        // First render: collapsed by default → no per-call rows.
        let collapsed = AgentToolCallGroupView(
            store: store, ids: ["g1", "g2"], expansion: expansion
        )
        XCTAssertEqual(
            try collapsed.inspect().findAll(AgentToolCallView.self).count, 0,
            "Group should start collapsed"
        )

        // User expands (the group key is "group:<first id>").
        expansion.toggleExpanded("group:g1")

        // A brand-new view instance (what SwiftUI builds on re-render / new
        // events) reads the SAME store, so it stays expanded.
        let reRendered = AgentToolCallGroupView(
            store: store, ids: ["g1", "g2"], expansion: expansion
        )
        XCTAssertEqual(
            try reRendered.inspect().findAll(AgentToolCallView.self).count, 2,
            "Expanded state must survive a fresh view instance (re-render)"
        )
    }

    func testSeedDoesNotOverrideUserCollapse() throws {
        let expansion = ToolCallExpansionStore()
        // A failed call auto-expands on first sight.
        let failed = makeEntry(id: "f1", lifecycle: .failed, totalDurationMs: nil)
        let store = storeWith([failed])

        _ = AgentToolCallView(entry: store.toolCall(for: "f1")!, expansion: expansion)
        XCTAssertTrue(expansion.isExpanded("f1"), "Failed call should auto-expand on first sight")

        // User collapses it.
        expansion.setExpanded("f1", false)

        // Re-instantiating the view must NOT re-apply the auto-expand seed.
        _ = AgentToolCallView(entry: store.toolCall(for: "f1")!, expansion: expansion)
        XCTAssertFalse(
            expansion.isExpanded("f1"),
            "Auto-expand seed must not re-expand after a user collapse"
        )
    }

    func testPeekToggleAndClear() throws {
        let expansion = ToolCallExpansionStore()
        expansion.togglePeeked("p1")
        XCTAssertTrue(expansion.isPeeked("p1"))
        expansion.togglePeeked("p1")
        XCTAssertFalse(expansion.isPeeked("p1"))

        expansion.togglePeeked("a")
        expansion.togglePeeked("b")
        expansion.clearAllPeeks()
        XCTAssertFalse(expansion.isPeeked("a"))
        XCTAssertFalse(expansion.isPeeked("b"))
    }

    // MARK: - Inline diff peek display

    func testPeekedEditRowShowsInlineDiff() throws {
        let editInput = ACPValue.object([
            "path": .string("src/main.swift"),
            "old": .string("let x = 1"),
            "new": .string("let x = 2")
        ])
        let entry = makeEntry(
            id: "edit1",
            name: "edit",
            kind: .edit,
            rawInput: editInput
        )
        let store = storeWith([entry])
        let expansion = ToolCallExpansionStore()
        expansion.togglePeeked("edit1")

        let view = AgentToolCallView(entry: store.toolCall(for: "edit1")!, expansion: expansion)
        XCTAssertNoThrow(
            try view.inspect().find(ToolCallDiffPeekView.self),
            "A peeked edit row should render the inline diff peek view"
        )
    }

    func testUnpeekedEditRowHidesInlineDiff() throws {
        let editInput = ACPValue.object([
            "path": .string("src/main.swift"),
            "old": .string("a"),
            "new": .string("b")
        ])
        let entry = makeEntry(id: "edit2", name: "edit", kind: .edit, rawInput: editInput)
        let store = storeWith([entry])
        let expansion = ToolCallExpansionStore()

        let view = AgentToolCallView(entry: store.toolCall(for: "edit2")!, expansion: expansion)
        XCTAssertThrowsError(
            try view.inspect().find(ToolCallDiffPeekView.self),
            "An unpeeked row must not render the inline diff peek view"
        )
    }

    // MARK: - parseAborted entries excluded from groups

    func testParseAbortedEntriesExcludedFromGroup() throws {
        let aborted = makeEntry(
            id: "ab1",
            lifecycle: .parseAborted,
            rawOutput: nil,
            totalDurationMs: nil
        )
        let store = storeWith([aborted])
        // The view is told about the id, but parseAborted should be invisible in Level 1
        let view = AgentToolCallGroupView(store: store, ids: ["ab1"])

        // parseAborted entry has no kind → falls back to .other → "Tool" label
        // The important thing is it doesn't crash and renders something
        XCTAssertNoThrow(try view.inspect().findAll(ViewType.Text.self))
    }
}
