//
//  TranscriptViewDensityTests.swift
//  BurinAppTests
//
//  ViewInspector coverage for transcript density in the IDE (#7744): grouping
//  breaks on messages, failures stay solitary, coded notices hide by density.
//  Shares the scaffolding helpers declared in TranscriptViewSnapshotTests.
//

import BurinCore
import SwiftUI
import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
extension TranscriptViewSnapshotTests {

    func testSevenReadsBrokenByAnAssistantMessageRenderAsTwoGroups() throws {
        let startedAt = Date(timeIntervalSince1970: 1_000)
        let store = TranscriptStore()
        for index in 0..<4 {
            appendToolCall(store, id: "read-\(index)", name: "read", kind: .read, startedAt: startedAt.addingTimeInterval(Double(index)))
        }
        let entries = [
            ChatEntry(kind: .assistantText, text: "Found it", origin: .transcript, stream: .conversation, timestamp: startedAt.addingTimeInterval(4.5))
        ]
        for index in 4..<7 {
            appendToolCall(store, id: "read-\(index)", name: "read", kind: .read, startedAt: startedAt.addingTimeInterval(Double(index) + 1))
        }

        let view = makeTranscriptView(prefix: "agent", entries: entries, store: store)
        let groups = try view.inspect().findAll(AgentToolCallGroupView.self)
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(try groups.map { try $0.actualView().ids.count }, [4, 3])
    }

    func testAFailedToolCallInARunKeepsItsOwnRow() throws {
        let startedAt = Date(timeIntervalSince1970: 1_000)
        let store = TranscriptStore()
        appendToolCall(store, id: "read-1", name: "read", kind: .read, startedAt: startedAt)
        store.apply(.beginToolCall(toolCallId: "read-2", name: "read", kind: .read, lifecycle: .executing, startedAt: startedAt.addingTimeInterval(1)))
        store.apply(.updateToolCall(toolCallId: "read-2", patch: ToolCallPatch(lifecycle: .failed, totalDurationMs: 10)))
        appendToolCall(store, id: "read-3", name: "read", kind: .read, startedAt: startedAt.addingTimeInterval(2))

        let view = makeTranscriptView(prefix: "agent", entries: [], store: store)
        let groups = try view.inspect().findAll(AgentToolCallGroupView.self)
        XCTAssertEqual(try groups.map { try $0.actualView().ids }, [["read-1"], ["read-2"], ["read-3"]])
    }

    func testDiagnosticNoticesAreAbsentBelowFullAndAnUnclassifiedCodeRenders() throws {
        let store = TranscriptStore()
        var census = ChatEntry(kind: .assistantText, text: "[warn] 12 unserved operations", origin: .system, stream: .activity)
        census.notice = TranscriptNotice(text: census.text, level: .warn, code: "HARN-CAP-008")
        var unknown = ChatEntry(kind: .assistantText, text: "[warn] something new", origin: .system, stream: .activity)
        unknown.notice = TranscriptNotice(text: unknown.text, level: .warn, code: "HARN-NEW-0001")
        let entries = [census, unknown]

        func texts(at density: TranscriptDensity) throws -> [String] {
            try makeTranscriptView(prefix: "agent", entries: entries, store: store, density: density)
                .inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        }
        XCTAssertFalse(try texts(at: .minimal).contains("agent: [warn] 12 unserved operations"))
        XCTAssertFalse(try texts(at: .standard).contains("agent: [warn] 12 unserved operations"))
        XCTAssertTrue(try texts(at: .full).contains("agent: [warn] 12 unserved operations"))
        XCTAssertTrue(try texts(at: .standard).contains("agent: [warn] something new"), "absence must not read as safe to hide")
    }

    func testAHiddenNoticeDoesNotBreakARunOfToolCalls() throws {
        let startedAt = Date(timeIntervalSince1970: 1_000)
        let store = TranscriptStore()
        appendToolCall(store, id: "read-1", name: "read", kind: .read, startedAt: startedAt)
        appendToolCall(store, id: "read-2", name: "read", kind: .read, startedAt: startedAt.addingTimeInterval(2))
        var census = ChatEntry(kind: .assistantText, text: "[warn] census", origin: .system, stream: .activity, timestamp: startedAt.addingTimeInterval(1))
        census.notice = TranscriptNotice(text: census.text, level: .warn, code: "HARN-CAP-008")

        let standard = makeTranscriptView(prefix: "agent", entries: [census], store: store, density: .standard)
        XCTAssertEqual(try standard.inspect().findAll(AgentToolCallGroupView.self).count, 1)
        let full = makeTranscriptView(prefix: "agent", entries: [census], store: store, density: .full)
        XCTAssertEqual(try full.inspect().findAll(AgentToolCallGroupView.self).count, 2)
    }

    func testFullRendersOrdinarySingletonOutputWithoutGroupExpansion() throws {
        let startedAt = Date(timeIntervalSince1970: 1_000)
        let store = TranscriptStore()
        appendToolCall(store, id: "search-1", name: "search", kind: .search, startedAt: startedAt)
        store.apply(.updateToolCall(
            toolCallId: "search-1",
            patch: ToolCallPatch(rawOutput: .string("full-output-sentinel"))
        ))

        let standard = makeTranscriptView(
            prefix: "agent",
            entries: [],
            store: store,
            density: .standard
        )
        let standardTexts = try standard.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertFalse(standardTexts.contains("full-output-sentinel"))

        let full = makeTranscriptView(
            prefix: "agent",
            entries: [],
            store: store,
            density: .full
        )
        let fullTexts = try full.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(fullTexts.contains("full-output-sentinel"))
        XCTAssertEqual(try full.inspect().findAll(AgentToolCallView.self).count, 1)
    }

    func testExpandedCallBreaksAMinimalGroupAndKeepsItsDetailsVisible() throws {
        let startedAt = Date(timeIntervalSince1970: 1_000)
        let store = TranscriptStore()
        for index in 0..<3 {
            appendToolCall(
                store,
                id: "read-\(index)",
                name: "read",
                kind: .read,
                startedAt: startedAt.addingTimeInterval(Double(index))
            )
        }
        store.apply(.updateToolCall(
            toolCallId: "read-1",
            patch: ToolCallPatch(rawOutput: .string("expanded-output-sentinel"))
        ))
        let expansion = ToolCallExpansionStore()
        expansion.setExpanded("read-1", true)

        let view = makeTranscriptView(
            prefix: "agent",
            entries: [],
            store: store,
            density: .minimal,
            expansion: expansion
        )
        let rows = try view.inspect().findAll(AgentToolCallGroupView.self)
        XCTAssertEqual(try rows.map { try $0.actualView().ids }, [["read-0"], ["read-1"], ["read-2"]])
        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("expanded-output-sentinel"))
    }

    func testPeekedCallBreaksAMinimalGroupAndKeepsItsDiffVisible() throws {
        let startedAt = Date(timeIntervalSince1970: 1_000)
        let store = TranscriptStore()
        for index in 0..<3 {
            appendToolCall(
                store,
                id: "edit-\(index)",
                name: "edit",
                kind: .edit,
                startedAt: startedAt.addingTimeInterval(Double(index))
            )
        }
        store.apply(.updateToolCall(
            toolCallId: "edit-1",
            patch: ToolCallPatch(rawInput: .object([
                "path": .string("src/main.swift"),
                "old": .string("let value = 1"),
                "new": .string("let value = 2")
            ]))
        ))
        let expansion = ToolCallExpansionStore()
        expansion.togglePeeked("edit-1")

        let view = makeTranscriptView(
            prefix: "agent",
            entries: [],
            store: store,
            density: .minimal,
            expansion: expansion
        )
        let rows = try view.inspect().findAll(AgentToolCallGroupView.self)
        XCTAssertEqual(try rows.map { try $0.actualView().ids }, [["edit-0"], ["edit-1"], ["edit-2"]])
        XCTAssertEqual(try view.inspect().findAll(ToolCallDiffPeekView.self).count, 1)
    }

    func testTheGroupRowAnnouncesItsCountAndExpansionAffordance() throws {
        let startedAt = Date(timeIntervalSince1970: 1_000)
        let store = TranscriptStore()
        for index in 0..<3 {
            appendToolCall(store, id: "read-\(index)", name: "read", kind: .read, startedAt: startedAt.addingTimeInterval(Double(index)))
        }
        let view = makeTranscriptView(prefix: "agent", entries: [], store: store)
        let button = try view.inspect().find(AgentToolCallGroupView.self).find(ViewType.Button.self)
        XCTAssertTrue(try button.accessibilityLabel().string().contains("3"))
        XCTAssertEqual(try button.accessibilityValue().string(), "Collapsed, Completed")
        XCTAssertTrue(try button.accessibilityHint().string().lowercased().contains("expand"))
    }
}
