//
//  TestbenchTapeTests.swift
//  BurinAppTests
//

import XCTest
@testable import BurinApp
import BurinCore

final class TestbenchTapeTests: XCTestCase {
    func testLoadsTapeAnnotationsAndOverlaySnapshot() throws {
        let root = try makeScratchRoot()
        let tapeURL = try writeTapeBundle(root: root, tapeName: "run.tape")

        let tape = try TestbenchTape.load(from: tapeURL)

        XCTAssertEqual(tape.header.version, 1)
        XCTAssertEqual(tape.header.scriptPath, "scripts/demo.harn")
        XCTAssertEqual(tape.records.map(\.kind), ["clock_read", "llm_call", "file_write", "file_delete"])
        XCTAssertEqual(tape.annotations(for: 1).map(\.kind), ["marker"])

        let overlay = tape.overlaySnapshot(upTo: 3)
        XCTAssertEqual(overlay.changes.map(\.path), ["doomed.txt", "out.txt"])
        XCTAssertTrue(overlay.unifiedDiffPreview.contains("+++ b/out.txt"))
        XCTAssertFalse(overlay.unifiedDiffPreview.contains("sk-test-secret"))
    }

    func testPayloadRenderingRedactsSecretsAndHiddenReasoning() throws {
        let root = try makeScratchRoot()
        let tape = try TestbenchTape.load(from: writeTapeBundle(root: root, tapeName: "run.tape"))
        let llm = try XCTUnwrap(tape.record(seq: 1))

        let rendered = tape.prettyPayload(for: llm)

        XCTAssertTrue(rendered.contains("[hidden]"))
        XCTAssertTrue(rendered.contains("[redacted]"))
        XCTAssertFalse(rendered.contains("private chain of thought"))
        XCTAssertFalse(rendered.contains("sk-test-secret"))
        XCTAssertFalse(rendered.contains("ghs_abcdefghijklmnopqrstuvwxyzABCDEFGHIJ"))
        XCTAssertFalse(rendered.contains("AKIAABCDEFGHIJKLMNOP"))
        XCTAssertTrue(rendered.contains("sk-feature-branch"))
    }

    func testPayloadRenderingRedactsAuthorizationAndEscapedNewlineSecrets() {
        let payload: [String: HarnValue] = [
            "headers": .string("Authorization: Bearer provider-secret-key"),
            "log": .string(#"FIREWORKS_API_KEY=fireworks-escaped-secret\nx-api-key: provider-secret-key"#),
            "safe": .string("Set FIREWORKS_API_KEY in your environment")
        ]

        let rendered = TestbenchPayloadRedactor.prettyJSON(TestbenchPayloadRedactor.redact(payload))

        XCTAssertTrue(rendered.contains("Authorization: Bearer [redacted]"))
        XCTAssertTrue(rendered.contains(#"FIREWORKS_API_KEY=[redacted]\\nx-api-key: [redacted]"#))
        XCTAssertTrue(rendered.contains("Set FIREWORKS_API_KEY in your environment"))
        XCTAssertFalse(rendered.contains("fireworks-escaped-secret"))
        XCTAssertFalse(rendered.contains("provider-secret-key"))
    }

    func testPayloadRenderingStructurallyExcludesProtectedProfileValues() {
        let sentinel = "profile-value-must-never-reach-a-tape"
        let payload: [String: HarnValue] = [
            "protected_values": .dict([
                "legal_identity": .dict(["given_name": .string(sentinel)]),
                "travel_documents": .list([.dict(["number": .string(sentinel)])])
            ]),
            "metadata": .dict([
                "field_classes": .list([.string("legal_identity"), .string("travel_documents")])
            ])
        ]

        let rendered = TestbenchPayloadRedactor.prettyJSON(TestbenchPayloadRedactor.redact(payload))

        XCTAssertFalse(rendered.contains(sentinel))
        XCTAssertTrue(rendered.contains("[redacted]"))
        XCTAssertTrue(rendered.contains("legal_identity"))
        XCTAssertTrue(rendered.contains("travel_documents"))
    }

    func testLLMFixtureWriterExportsResponsesFromTape() throws {
        let root = try makeScratchRoot()
        let tapeURL = try writeTapeBundle(root: root, tapeName: "run.tape")
        let outputDir = root.appendingPathComponent(".burin/testbench/replay-llm-fixtures", isDirectory: true)

        let output = try XCTUnwrap(
            TestbenchReplayFixtureWriter.writeLLMFixture(fromTapeAt: tapeURL, toDirectory: outputDir)
        )
        let text = try String(contentsOf: output, encoding: .utf8)

        XCTAssertTrue(text.contains("\"text\":\"fixture answer\""))
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
    }

    func testDiscoveryFindsTapeBinAndTapeFiles() throws {
        let root = try makeScratchRoot()
        let runs = root.appendingPathComponent(".harn-runs/demo", isDirectory: true)
        try FileManager.default.createDirectory(at: runs, withIntermediateDirectories: true)
        _ = try writeTapeBundle(root: runs, tapeName: "run.tape")
        _ = try writeTapeBundle(root: runs, tapeName: "tape.bin")

        let summaries = TestbenchTapeDiscovery.discover(projectRoot: root.path)

        XCTAssertEqual(Set(summaries.map(\.displayName)), ["run.tape", "tape.bin"])
        XCTAssertTrue(summaries.allSatisfy { $0.runID == "demo" })
    }

    private func makeScratchRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-testbench-tape-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    @discardableResult
    private func writeTapeBundle(root: URL, tapeName: String) throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let tapeURL = root.appendingPathComponent(tapeName, isDirectory: false)
        let sidecar = URL(fileURLWithPath: tapeURL.path + ".cas", isDirectory: true)
        try FileManager.default.createDirectory(at: sidecar, withIntermediateDirectories: true)
        try "api_key=sk-test-secret\nhello overlay\n".write(
            to: sidecar.appendingPathComponent("content-hash"),
            atomically: true,
            encoding: .utf8
        )

        // swiftlint:disable line_length
        let tape = """
        {"type":"header","version":1,"harn_version":"0.8.11","started_at_unix_ms":1767225600000,"script_path":"scripts/demo.harn","argv":["--demo"]}
        {"type":"record","seq":0,"virtual_time_ms":1767225600000,"monotonic_ms":0,"kind":"clock_read","source":"wall","value_ms":1767225600000}
        {"type":"record","seq":1,"virtual_time_ms":1767225600000,"monotonic_ms":0,"kind":"llm_call","request_digest":"abc","response":{"text":"fixture answer","thinking":"private chain of thought","api_key":"sk-test-secret","message":"github token ghs_abcdefghijklmnopqrstuvwxyzABCDEFGHIJ","aws":"AKIAABCDEFGHIJKLMNOP","branch":"sk-feature-branch"}}
        {"type":"record","seq":2,"virtual_time_ms":1767225600100,"monotonic_ms":100,"kind":"file_write","path":"out.txt","content_hash":"content-hash","len_bytes":22}
        {"type":"record","seq":3,"virtual_time_ms":1767225600200,"monotonic_ms":200,"kind":"file_delete","path":"doomed.txt"}
        """
        // swiftlint:enable line_length
        try tape.write(to: tapeURL, atomically: true, encoding: .utf8)

        // swiftlint:disable line_length
        let annotations = """
        # comment survives authoring
        {"type":"header","schema_version":1,"tape_path":"\(tapeName)","harn_version":"0.8.11"}
        {"type":"annotation","id":"ann_marker","event_id":1,"kind":"marker","evidence":"pause here","author":{"id":"alice","kind":"human","surface":"burin-code"},"timestamp":"2026-05-10T17:00:00Z"}
        """
        // swiftlint:enable line_length
        try annotations.write(
            to: URL(fileURLWithPath: tapeURL.path + ".annotations.jsonl"),
            atomically: true,
            encoding: .utf8
        )
        return tapeURL
    }
}
