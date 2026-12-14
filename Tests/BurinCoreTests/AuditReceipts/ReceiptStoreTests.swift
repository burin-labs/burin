import Foundation
import XCTest
@testable import BurinCore

/// Tests for the cross-platform receipt tail/parse layer used by the
/// IDE audit-trail panel. The Swift parser locks down
/// the JSON contract Harn's `with_audit_log` middleware emits, so a
/// rename in harn shows up here immediately.
final class ReceiptStoreTests: XCTestCase {

    // MARK: - Fixtures

    private static let fixtureLine = #"""
    {"schema_version":1,"session_id":"session-1","run_id":"run-1","tool_call_id":"tc-1","tool_name":"read_file","iteration":2,"turn_index":1,"emit_order":0,"reason":"Read project context","kind":"read","executor":"harn","status":"ok","error_category":null,"duration_ms":7,"args_hash":"0000000000000000000000000000000000000000000000000000000000000000","result_hash":"1111111111111111111111111111111111111111111111111111111111111111","audit":{"layers":["consent","audit_log"],"summary":"Read project context"},"emitted_at":"2026-05-16T00:00:00Z","model":"mock","provider":"mock"}
    """#

    private static let consentDeniedLine = #"""
    {"schema_version":1,"session_id":"session-1","run_id":null,"tool_call_id":"tc-2","tool_name":"delete_file","iteration":3,"turn_index":1,"emit_order":1,"reason":"Roll back accidental write","kind":"delete","executor":"host_bridge","status":"consent_denied","error_category":"consent_denied","duration_ms":0,"args_hash":"a000000000000000000000000000000000000000000000000000000000000000","result_hash":null,"audit":{"layers":[{"name":"consent"}],"decision":"denied","reason":"user declined"},"emitted_at":"2026-05-16T00:00:01Z","model":"mock","provider":"mock"}
    """#

    // MARK: - Decoder

    func testDecodesCanonicalReceipt() throws {
        let receipt = try XCTUnwrap(try AuditReceiptDecoder.decode(line: Self.fixtureLine))
        XCTAssertEqual(receipt.sessionId, "session-1")
        XCTAssertEqual(receipt.toolCallId, "tc-1")
        XCTAssertEqual(receipt.toolName, "read_file")
        XCTAssertEqual(receipt.reason, "Read project context")
        XCTAssertEqual(receipt.kind, "read")
        XCTAssertEqual(receipt.executor, .harn)
        XCTAssertEqual(receipt.status, .ok)
        XCTAssertEqual(receipt.durationMs, 7)
        XCTAssertEqual(receipt.auditLayers, ["consent", "audit_log"])
        XCTAssertEqual(receipt.id, "session-1:tc-1")
    }

    func testDecodesConsentDeniedReceiptWithNullableFields() throws {
        let receipt = try XCTUnwrap(try AuditReceiptDecoder.decode(line: Self.consentDeniedLine))
        XCTAssertEqual(receipt.status, .consentDenied)
        XCTAssertEqual(receipt.errorCategory, "consent_denied")
        XCTAssertEqual(receipt.executor, .hostBridge)
        XCTAssertNil(receipt.raw.runId)
        XCTAssertNil(receipt.raw.resultHash)
        XCTAssertEqual(receipt.auditLayers, ["consent"])
    }

    func testDecoderSkipsBlankLines() throws {
        XCTAssertNil(try AuditReceiptDecoder.decode(line: ""))
        XCTAssertNil(try AuditReceiptDecoder.decode(line: "   \n  "))
    }

    func testDecodeFileBodySkipsMalformedLines() {
        let body = [
            Self.fixtureLine,
            "{ not json }",
            "",
            Self.consentDeniedLine
        ].joined(separator: "\n")

        let (receipts, malformed) = AuditReceiptDecoder.decode(jsonl: body)
        XCTAssertEqual(receipts.count, 2)
        XCTAssertEqual(malformed, 1)
        XCTAssertEqual(receipts.map(\.toolCallId), ["tc-1", "tc-2"])
    }

    // MARK: - Path classification

    func testIsReceiptJSONLPaths() {
        let stream = "/tmp/proj/.burin/receipts/session-1.jsonl"
        let harnStream = "/tmp/proj/.harn/receipts/abc.jsonl"
        let document = "/tmp/proj/.burin/receipts/" + ReceiptStore.harnpackReceiptFileName(
            bundleId: "demo",
            digestPrefix: "abcdef123456"
        )
        XCTAssertTrue(ReceiptStore.isSessionReceiptStream(path: stream))
        XCTAssertFalse(ReceiptStore.isHarnpackReceiptDocument(path: stream))
        XCTAssertTrue(ReceiptStore.isReceiptJSONL(path: stream))
        XCTAssertTrue(ReceiptStore.isReceiptJSONL(path: harnStream))
        XCTAssertTrue(ReceiptStore.isHarnpackReceiptDocument(path: document))
        XCTAssertFalse(ReceiptStore.isSessionReceiptStream(path: document))
        XCTAssertTrue(ReceiptStore.isReceiptJSONL(path: document))
        XCTAssertFalse(ReceiptStore.isReceiptJSONL(
            path: "/tmp/proj/.harn/events.sqlite"
        ))
        XCTAssertFalse(ReceiptStore.isReceiptJSONL(
            path: "/tmp/proj/notes.jsonl"
        ))
        XCTAssertFalse(ReceiptStore.isReceiptJSONL(
            path: "/tmp/proj/notes.json"
        ))
        XCTAssertFalse(ReceiptStore.isReceiptJSONL(
            path: "/tmp/proj/.burin/receipts/session-1.txt"
        ))
    }

    // MARK: - Store integration (initial scan + dedupe)

    func testRescanPicksUpReceiptsFromBothBurinAndHarnDirs() throws {
        let tmp = try makeTempProject()
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Drop one receipt under .burin/receipts and a different one
        // under .harn/receipts. Both should land in the store.
        try writeReceipt(
            line: Self.fixtureLine,
            relativePath: ".burin/receipts/session-1.jsonl",
            in: tmp
        )
        try writeReceipt(
            line: Self.consentDeniedLine,
            relativePath: ".harn/receipts/session-1.jsonl",
            in: tmp
        )

        let store = ReceiptStore(projectRoot: tmp)
        store.rescanAllFiles()

        let receipts = store.receipts(for: "session-1")
            .sorted { $0.toolCallId < $1.toolCallId }
        XCTAssertEqual(receipts.count, 2)
        XCTAssertEqual(receipts.map(\.toolCallId), ["tc-1", "tc-2"])
    }

    func testRescanPicksUpWriterShapedJsonReceipts() throws {
        let tmp = try makeTempProject()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let relativePath = ".burin/receipts/" + ReceiptStore.harnpackReceiptFileName(
            bundleId: "demo",
            digestPrefix: "abcdef123456"
        )
        try writeReceipt(line: Self.fixtureLine, relativePath: relativePath, in: tmp)

        let store = ReceiptStore(projectRoot: tmp)
        store.rescanAllFiles()

        XCTAssertEqual(store.receipts(for: "session-1").map(\.toolCallId), ["tc-1"])
    }

    func testRescanSkipsMalformedWriterShapedJson() throws {
        let tmp = try makeTempProject()
        defer { try? FileManager.default.removeItem(at: tmp) }

        try writeReceipt(
            line: "{ not json }",
            relativePath: ".burin/receipts/" + ReceiptStore.harnpackReceiptFileName(
                bundleId: "demo",
                digestPrefix: "deadbeef0001"
            ),
            in: tmp
        )

        let store = ReceiptStore(projectRoot: tmp)
        store.rescanAllFiles()
        XCTAssertTrue(store.receipts.isEmpty)
    }

    func testRescanIsIdempotentWithIncrementalAppends() throws {
        let tmp = try makeTempProject()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let path = ".burin/receipts/session-1.jsonl"
        try writeReceipt(line: Self.fixtureLine, relativePath: path, in: tmp)

        let store = ReceiptStore(projectRoot: tmp)
        store.rescanAllFiles()
        XCTAssertEqual(store.receipts.count, 1)

        // Second pass on the same file body must not duplicate.
        store.rescanAllFiles()
        XCTAssertEqual(store.receipts.count, 1)

        // Append a second line; rescan should pick up only the new one.
        try appendReceipt(line: Self.consentDeniedLine, relativePath: path, in: tmp)
        store.rescanAllFiles()
        XCTAssertEqual(store.receipts.count, 2)
    }

    func testEmptyProjectYieldsEmptyStore() throws {
        let tmp = try makeTempProject()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = ReceiptStore(projectRoot: tmp)
        store.rescanAllFiles()
        XCTAssertTrue(store.receipts.isEmpty)
        XCTAssertTrue(store.receipts(for: "session-1").isEmpty)
    }

    // MARK: - Concurrency

    /// Hammers background `receipts(for:)` readers against an ingest that
    /// appends on the main thread. Before the fix the Combine-path append
    /// mutated `receipts` without `lock`, so a background reader iterating
    /// the same Array raced an in-flight append (concurrent read/append on
    /// a Swift Array is undefined behavior). With both sides under `lock`
    /// the run is well-defined; this asserts functional correctness (no
    /// lost or duplicated receipts).
    ///
    /// Note: on the Combine path appends serialize onto the main queue, so
    /// this cannot *deterministically* force the read/append overlap — it
    /// is a stress test that surfaces the race under a thread sanitizer,
    /// not a proof. We drive the ingest from a background thread (so it
    /// takes the `DispatchQueue.main.async` arm) while pumping the main
    /// run loop, and keep readers busy for the whole window.
    func testConcurrentReadsDuringMainThreadIngest() throws {
        let tmp = try makeTempProject()
        defer { try? FileManager.default.removeItem(at: tmp) }

        // One file per receipt so ingest issues many separate appends,
        // maximizing interleave with the readers.
        let ingestCount = 120
        for index in 0..<ingestCount {
            try writeReceipt(
                line: Self.makeLine(session: "session-\(index)", toolCallId: "tc-\(index)"),
                relativePath: ".burin/receipts/session-\(index).jsonl",
                in: tmp
            )
        }

        let store = ReceiptStore(projectRoot: tmp)

        // Background readers exercise receipts(for:) for the whole window.
        // They yield between reads so they don't peg every core on a small CI
        // box and starve the ingest thread below (which on the non-Combine
        // path performs the appends synchronously itself).
        let stopped = MutexBox(initialState: false)
        let readers = DispatchGroup()
        for _ in 0..<4 {
            readers.enter()
            DispatchQueue.global().async {
                while !stopped.withLock({ $0 }) {
                    _ = store.receipts(for: "session-\(Int.random(in: 0..<ingestCount))")
                    usleep(100)
                }
                readers.leave()
            }
        }

        // Drive the ingest from a background thread so appendDedup takes
        // the async-to-main arm rather than the isMainThread arm.
        let ingested = expectation(description: "ingest completed")
        DispatchQueue.global().async {
            store.rescanAllFiles()
            ingested.fulfill()
        }
        wait(for: [ingested], timeout: 60)

        // Drain the main queue (where the appends were dispatched) until
        // every receipt has landed or we time out.
        let deadline = Date().addingTimeInterval(30)
        while store.receipts.count < ingestCount, Date() < deadline {
            _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }

        stopped.withLock { $0 = true }
        XCTAssertEqual(readers.wait(timeout: .now() + 5), .success)

        XCTAssertEqual(store.receipts.count, ingestCount)
        let ids = Set(store.receipts.map(\.id))
        XCTAssertEqual(ids.count, ingestCount, "no duplicate receipts")
        XCTAssertEqual(store.receipts(for: "session-7").map(\.toolCallId), ["tc-7"])
    }

    /// Builds a valid receipt line for a synthetic session/tool id by
    /// specializing the canonical fixture.
    private static func makeLine(session: String, toolCallId: String) -> String {
        fixtureLine
            .replacingOccurrences(of: #""session_id":"session-1""#, with: #""session_id":"\#(session)""#)
            .replacingOccurrences(of: #""tool_call_id":"tc-1""#, with: #""tool_call_id":"\#(toolCallId)""#)
    }

    // MARK: - Helpers

    private func makeTempProject() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReceiptStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private func writeReceipt(line: String, relativePath: String, in root: URL) throws {
        let target = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let body = line + "\n"
        try body.write(to: target, atomically: true, encoding: .utf8)
    }

    private func appendReceipt(line: String, relativePath: String, in root: URL) throws {
        let target = root.appendingPathComponent(relativePath)
        guard let data = (line + "\n").data(using: .utf8) else { return }
        let handle = try FileHandle(forWritingTo: target)
        defer { try? handle.close() }
        try handle.seekToEnd()
        handle.write(data)
    }
}
