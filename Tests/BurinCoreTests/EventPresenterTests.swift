//
//  EventPresenterTests.swift
//  BurinCoreTests
//
//  Fixture parity with the event-presentation spec
//  (`docs/event-presentation.md`) shared with the Rust TUI render layer.
//  Identical input scenarios must produce identical row sequences in
//  both implementations.
//

import Foundation
import XCTest
@testable import BurinCore

final class EventPresenterTests: XCTestCase {

    // MARK: - Family classification

    func testFamilyForWebSearchAndWebFetch() {
        XCTAssertEqual(EventPresenter.family(for: call(id: "a", name: "web_search")), .webSearch)
        XCTAssertEqual(EventPresenter.family(for: call(id: "a", name: "web_fetch")), .webFetch)
    }

    func testFamilyForMcpByExecutor() {
        let entry = call(
            id: "a",
            name: "search_pages",
            executor: .mcpServer(name: "linear")
        )
        XCTAssertEqual(EventPresenter.family(for: entry), .mcp)
    }

    func testFamilyForAgentLifecycleToolsTakesPrecedence() {
        let entry = call(
            id: "a",
            name: "subagent_pause",
            kind: .other,
            executor: .mcpServer(name: "lifecycle")
        )
        XCTAssertEqual(EventPresenter.family(for: entry), .agentLifecycle)
    }

    func testFamilyForLspByNamePrefix() {
        XCTAssertEqual(EventPresenter.family(for: call(id: "a", name: "lsp_hover")), .lsp)
    }

    func testFamilyForLookup() {
        XCTAssertEqual(EventPresenter.family(for: call(id: "a", name: "tool_search")), .lookup)
        XCTAssertEqual(EventPresenter.family(for: call(id: "a", name: "lookup")), .lookup)
    }

    func testFamilyDefaultForPlainRead() {
        let entry = call(id: "a", name: "read", kind: .read, args: ["path": "x.ts"])
        XCTAssertEqual(EventPresenter.family(for: entry), .default)
    }

    // MARK: - Aggregation

    func testWebSearchGroupCountsCallsAndKeepsSamples() {
        let calls: [ToolCallEntry] = [
            call(id: "1", name: "web_search", args: ["query": "how to use react hooks"]),
            call(id: "2", name: "web_search", args: ["query": "react useEffect dependencies"]),
            call(id: "3", name: "web_search", args: ["query": "typescript narrow types"])
        ]
        let g = EventPresenter.makeGroupRow(family: .webSearch, calls: calls)
        XCTAssertEqual(g.family, .webSearch)
        XCTAssertEqual(g.count, 3)
        XCTAssertEqual(g.samples.count, 3)
        let label = EventPresenter.groupLabel(for: g)
        let generic = EventPresenter.makeGroupRow(family: .default, calls: calls)
        XCTAssertTrue(label.contains(String(calls.count)))
        XCTAssertNotEqual(label, EventPresenter.groupLabel(for: generic))
    }

    func testMcpGroupNamesItsServer() {
        let calls: [ToolCallEntry] = [
            call(id: "1", name: "search_pages", executor: .mcpServer(name: "linear")),
            call(id: "2", name: "create_page", executor: .mcpServer(name: "linear"))
        ]
        let g = EventPresenter.makeGroupRow(family: .mcp, calls: calls)
        XCTAssertEqual(g.family, .mcp)
        XCTAssertEqual(g.mcpServer, "linear")
        XCTAssertEqual(g.count, 2)
    }

    func testFailedRollsUpToGroupStatus() {
        let calls: [ToolCallEntry] = [
            call(id: "1", name: "web_search", args: ["query": "a one"]),
            call(
                id: "2",
                name: "web_search",
                args: ["query": "b two"],
                lifecycle: .failed
            )
        ]
        let g = EventPresenter.makeGroupRow(family: .webSearch, calls: calls)
        XCTAssertEqual(g.status, .failed)
    }

    func testTotalDurationAcrossGroupedCalls() {
        let calls: [ToolCallEntry] = [
            call(id: "1", name: "web_search", args: ["query": "react foo"], totalDurationMs: 300),
            call(id: "2", name: "web_search", args: ["query": "react bar"], totalDurationMs: 700)
        ]
        let g = EventPresenter.makeGroupRow(family: .webSearch, calls: calls)
        XCTAssertEqual(g.totalDurationMs, 1000)
    }

    // MARK: - Agent lifecycle presentation

    func testPresentsSubagentPauseWithReason() {
        let entry = call(
            id: "pause",
            name: "subagent_pause",
            kind: .other,
            args: ["handle": "abcdef1234567890", "reason": "waiting on review"]
        )
        let presentation = EventPresenter.agentLifecyclePresentation(for: entry)
        XCTAssertEqual(presentation?.tool, .subagentPause)
        XCTAssertEqual(presentation?.accent, .pause)
        XCTAssertTrue(presentation?.headline.contains("abcdef12") == true)
        XCTAssertTrue(presentation?.headline.contains("waiting on review") == true)
        XCTAssertTrue(presentation?.accessibilityLabel.contains("abcdef12") == true)
        XCTAssertTrue(presentation?.accessibilityLabel.contains("waiting on review") == true)
    }

    func testPresentsSubagentPauseWithoutOptionalArgs() {
        let entry = call(id: "pause", name: "subagent_pause", kind: .other)
        let presentation = EventPresenter.agentLifecyclePresentation(for: entry)
        XCTAssertFalse(presentation?.headline.isEmpty ?? true)
        XCTAssertFalse(presentation?.accessibilityLabel.isEmpty ?? true)
    }

    func testPresentsSubagentResumeWithInputPreview() {
        let entry = call(
            id: "resume",
            name: "subagent_resume",
            kind: .other,
            args: [
                "handle": "1234567890abcdef",
                "input": "review approved",
                "continue_transcript": false
            ]
        )
        let presentation = EventPresenter.agentLifecyclePresentation(for: entry)
        XCTAssertEqual(presentation?.tool, .subagentResume)
        XCTAssertEqual(presentation?.accent, .resume)
        XCTAssertTrue(presentation?.headline.contains("12345678") == true)
        XCTAssertFalse(presentation?.detail?.isEmpty ?? true)
        XCTAssertTrue(presentation?.inputPreview?.contains("review approved") == true)
        XCTAssertTrue(presentation?.accessibilityLabel.contains("12345678") == true)
        XCTAssertTrue(presentation?.accessibilityLabel.contains("review approved") == true)
    }

    func testPresentsSubagentResumeWithoutOptionalArgs() {
        let entry = call(
            id: "resume",
            name: "subagent_resume",
            kind: .other,
            args: ["handle": "1234567890abcdef"]
        )
        let presentation = EventPresenter.agentLifecyclePresentation(for: entry)
        XCTAssertTrue(presentation?.headline.contains("12345678") == true)
        XCTAssertNil(presentation?.detail)
        XCTAssertNil(presentation?.inputPreview)
        XCTAssertTrue(presentation?.accessibilityLabel.contains("12345678") == true)
    }

    func testPresentsAgentAwaitResumptionWithConditions() {
        let entry = call(
            id: "await",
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
        let presentation = EventPresenter.agentLifecyclePresentation(for: entry)
        XCTAssertEqual(presentation?.tool, .agentAwaitResumption)
        XCTAssertEqual(presentation?.accent, .await)
        XCTAssertTrue(presentation?.headline.contains("waiting on approval") == true)
        XCTAssertTrue(presentation?.detail?.contains("user_resume") == true)
        XCTAssertTrue(presentation?.detail?.contains("30m") == true)
        XCTAssertTrue(presentation?.detail?.contains("abort") == true)
        XCTAssertTrue(presentation?.accessibilityLabel.contains("waiting on approval") == true)
        XCTAssertTrue(presentation?.accessibilityLabel.contains("user_resume") == true)
    }

    func testPresentsAgentAwaitResumptionFromBareReason() {
        let entry = call(
            id: "await",
            name: "agent_await_resumption",
            kind: .other,
            rawInput: .string("waiting for deploy")
        )
        let presentation = EventPresenter.agentLifecyclePresentation(for: entry)
        XCTAssertTrue(presentation?.headline.contains("waiting for deploy") == true)
        XCTAssertNil(presentation?.detail)
    }

    // MARK: - Channel presentation

    func testChannelBatchLabelUsesObservedEventProgress() {
        let entry = ChannelMatchEntry(
            eventId: "channel_evt_1",
            triggerId: "trigger-release",
            bindingKey: "repo:harn",
            nameResolved: "tenant:default:pr.merged",
            scope: "tenant",
            scopeId: "default",
            matchedAtISO: "2026-05-25T00:00:00Z",
            handlerKind: "agent",
            handlerResultKind: "queued",
            batchKey: "repo:harn",
            batchSize: 3,
            batchWindowMs: 47 * 60 * 1_000,
            batchEventIds: ["channel_evt_1", "channel_evt_2"]
        )

        XCTAssertEqual(
            EventPresenter.channelMatchBatchLabel(entry),
            "Batch 2/3, window 47m, key repo:harn, events channel_,channel_"
        )
    }

    // MARK: - Fixture helper

    private func call(
        id: String,
        name: String,
        kind: ACPToolKind? = nil,
        executor: ACPToolExecutor? = nil,
        args: [String: Any] = [:],
        rawInput: ACPValue? = nil,
        rawOutput: [String: Any]? = nil,
        lifecycle: ToolCallLifecycle = .completed,
        totalDurationMs: UInt64? = nil
    ) -> ToolCallEntry {
        let input = rawInput ?? ACPValue(jsonObject: args)
        let output = rawOutput.flatMap { ACPValue(jsonObject: $0) }
        return ToolCallEntry(
            id: id,
            name: name,
            kind: kind,
            executor: executor,
            lifecycle: lifecycle,
            rawInput: input,
            rawOutput: output,
            totalDurationMs: totalDurationMs
        )
    }
}
