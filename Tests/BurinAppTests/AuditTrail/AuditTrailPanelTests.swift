//
//  AuditTrailPanelTests.swift
//  BurinAppTests
//
//  ViewInspector tests for the IDE audit-trail panel.
//  Covers the empty state and a populated state with two receipts of
//  different statuses. We aren't using literal image snapshots here —
//  ViewInspector lets us assert on the rendered text/structure, which
//  is more stable across SwiftUI releases.
//

import AcceptanceSupport
import BurinCore
import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
final class AuditTrailPanelTests: XCTestCase {

    // MARK: - Fixtures

    private func makeStore(with receipts: [AuditReceipt]) throws -> ReceiptStore {
        // ReceiptStore wires a FileSystemWatcher in its initializer; on macOS
        // FSEvents traps under CI's parallel test runner if the watched path
        // doesn't exist, so the directory exists before the store is built.
        let tmp = try makeTemporaryDirectory(prefix: "audit-trail-tests")
        let store = ReceiptStore(projectRoot: tmp)
        for receipt in receipts {
            // Directly seed the published list. Same as the codepath
            // `ingestFile` walks, just without I/O.
            let line = try? JSONEncoder().encode(receipt.raw)
            if let line = line, let s = String(data: line, encoding: .utf8) {
                let (parsed, _) = AuditReceiptDecoder.decode(jsonl: s)
                for p in parsed {
                    store.receipts.append(p)
                }
            }
        }
        return store
    }

    private struct ReceiptSpec {
        let toolName: String
        let kind: String?
        let reason: String?
        let status: HarnToolCallReceiptStatus
        let durationMs: Int
        let executor: HarnToolCallReceiptExecutor?
        var toolCallId: String = UUID().uuidString
        var sessionId: String = "test-session"
    }

    private func makeReceipt(_ spec: ReceiptSpec) -> AuditReceipt {
        // Build via JSON since HarnToolCallReceipt does not expose a
        // public memberwise init (it's the generated codable mirror of
        // the harn-side struct).
        let executorRaw: Any = spec.executor.map { $0.rawValue as Any } ?? NSNull()
        let resultHash: Any = spec.status == .ok ? String(repeating: "1", count: 64) : NSNull()
        let payload: [String: Any] = [
            "schema_version": 1,
            "session_id": spec.sessionId,
            "run_id": "test-run",
            "tool_call_id": spec.toolCallId,
            "tool_name": spec.toolName,
            "iteration": 1,
            "turn_index": 0,
            "emit_order": 0,
            "reason": spec.reason ?? NSNull(),
            "kind": spec.kind ?? NSNull(),
            "executor": executorRaw,
            "status": spec.status.rawValue,
            "error_category": spec.status == .ok ? NSNull() : "fault" as Any,
            "duration_ms": spec.durationMs,
            "args_hash": String(repeating: "0", count: 64),
            "result_hash": resultHash,
            "audit": [
                "layers": ["consent", "audit_log"],
                "summary": spec.reason ?? ""
            ] as [String: Any],
            "emitted_at": "2026-05-17T19:00:00Z",
            "model": "mock",
            "provider": "mock"
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let raw = try? JSONDecoder().decode(HarnToolCallReceipt.self, from: data) else {
            fatalError("test fixture failed to encode HarnToolCallReceipt")
        }
        return AuditReceipt(raw: raw)
    }

    // MARK: - Empty state

    func testEmptyStateRendersPlaceholder() throws {
        let store = try makeStore(with: [])
        let panel = AuditTrailPanel(store: store)
        let texts = try panel.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(
            texts.contains(where: { $0.contains("Nothing recorded yet") }),
            "Expected empty-state placeholder; got: \(texts)"
        )
        XCTAssertNoThrow(
            try panel.inspect().find(viewWithAccessibilityIdentifier: "AuditTrailPanel.EmptyState")
        )
    }

    // MARK: - Populated state

    func testPopulatedStateShowsRowsWithReasonAndStatus() throws {
        let okReceipt = makeReceipt(ReceiptSpec(
            toolName: "read_file",
            kind: "read",
            reason: "Inspect entrypoint",
            status: .ok,
            durationMs: 42,
            executor: .harn
        ))
        let deniedReceipt = makeReceipt(ReceiptSpec(
            toolName: "delete_file",
            kind: "delete",
            reason: "Roll back accidental write",
            status: .consentDenied,
            durationMs: 0,
            executor: .hostBridge
        ))
        let store = try makeStore(with: [okReceipt, deniedReceipt])

        let panel = AuditTrailPanel(store: store)
        let texts = try panel.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }

        XCTAssertTrue(texts.contains("read_file"),
                      "Expected 'read_file' tool name; got: \(texts)")
        XCTAssertTrue(texts.contains("delete_file"),
                      "Expected 'delete_file' tool name; got: \(texts)")
        XCTAssertTrue(texts.contains("Inspect entrypoint"),
                      "Expected reason text 'Inspect entrypoint'; got: \(texts)")
        XCTAssertTrue(texts.contains("Roll back accidental write"),
                      "Expected reason text for denied call; got: \(texts)")
        XCTAssertTrue(texts.contains("OK"),
                      "Expected 'OK' status badge; got: \(texts)")
        XCTAssertTrue(texts.contains("DENIED"),
                      "Expected 'DENIED' status badge; got: \(texts)")
        XCTAssertTrue(texts.contains("42ms"),
                      "Expected duration '42ms'; got: \(texts)")
    }

    func testReceiptCountHeaderUpdates() throws {
        let receipt = makeReceipt(ReceiptSpec(
            toolName: "search",
            kind: "search",
            reason: "Find call sites",
            status: .ok,
            durationMs: 12,
            executor: .harn
        ))
        let store = try makeStore(with: [receipt])
        let panel = AuditTrailPanel(store: store)
        let texts = try panel.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(
            texts.contains("Actions: 1"),
            "Expected the localized action count; got: \(texts)"
        )
    }

    func testSessionFilterExcludesOtherSessions() throws {
        let mine = makeReceipt(ReceiptSpec(
            toolName: "read_file",
            kind: "read",
            reason: "Read mine",
            status: .ok,
            durationMs: 5,
            executor: .harn
        ))
        let other = makeReceipt(ReceiptSpec(
            toolName: "edit_file",
            kind: "edit",
            reason: "Edit other",
            status: .ok,
            durationMs: 7,
            executor: .harn,
            sessionId: "other-session"
        ))
        let store = try makeStore(with: [mine, other])

        let panel = AuditTrailPanel(store: store, sessionId: "test-session")
        let texts = try panel.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("read_file"),
                      "Expected own session row; got: \(texts)")
        XCTAssertFalse(texts.contains("edit_file"),
                       "Expected other session to be filtered out; got: \(texts)")
    }
}
