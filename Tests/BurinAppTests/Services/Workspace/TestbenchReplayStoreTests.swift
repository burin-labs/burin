//
//  TestbenchReplayStoreTests.swift
//  BurinAppTests
//

import XCTest
@testable import BurinApp

@MainActor
final class TestbenchReplayStoreTests: XCTestCase {
    func testConfigureFindsTheRunAndOpensItsFirstModelCall() async throws {
        let root = try makeScratchRoot()
        try writeRun(projectRoot: root)
        let store = TestbenchReplayStore()

        store.configure(projectRoot: root.path)
        await store.waitUntilLoaded()

        XCTAssertEqual(store.tapes.map(\.runID), ["demo"])
        // A run opens on the agent's first model call, not the clock read before it.
        XCTAssertEqual(store.selectedSeq, 1)
        XCTAssertEqual(store.selectedCall?.summary.index, 1)
    }

    /// Harn replays only the format it writes, so an older recording says so
    /// before Replay instead of failing after it. Only the version differs.
    func testAnOlderRecordingSaysSoBeforeReplay() async throws {
        let older = String(localized: "This recording is from an older version; record it again to replay it.")
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/run-tape-prompt-spans", isDirectory: true)
        let tape = try String(contentsOf: fixture.appendingPathComponent("run.tape"), encoding: .utf8)
        let newline = try XCTUnwrap(tape.firstIndex(of: "\n"))
        let (header, records) = (String(tape[..<newline]), String(tape[newline...]))
        for version in [RunTapeFormat.branchable - 1, RunTapeFormat.branchable] {
            let root = try makeScratchRoot()
            let run = TestbenchTapeDiscovery.folder(projectRoot: root.path).appendingPathComponent("run", isDirectory: true)
            try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: fixture.appendingPathComponent("run.tape.cas"),
                                             to: run.appendingPathComponent("run.tape.cas"))
            let stamped = header.replacingOccurrences(of: #""version":\d+"#, with: "\"version\":\(version)",
                                                      options: .regularExpression)
            try (stamped + records).write(to: run.appendingPathComponent("run.tape"), atomically: true, encoding: .utf8)
            let store = TestbenchReplayStore()
            store.configure(projectRoot: root.path)
            await store.waitUntilLoaded()
            XCTAssertEqual(store.timeline?.version, version)
            XCTAssertEqual(store.replayUnavailableReason == older, version < RunTapeFormat.branchable,
                           "format \(version): \(store.replayUnavailableReason ?? "available")")
        }
    }

    private func makeScratchRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-testbench-replay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func writeRun(projectRoot: URL) throws {
        let run = TestbenchTapeDiscovery.folder(projectRoot: projectRoot.path).appendingPathComponent("demo", isDirectory: true)
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        let tape = """
        {"type":"header","version":1,"harn_version":"0.8.11","script_path":"scripts/demo.harn","argv":["--demo"]}
        {"type":"record","seq":0,"virtual_time_ms":10,"monotonic_ms":0,"kind":"clock_read","source":"wall","value_ms":10}
        {"type":"record","seq":1,"virtual_time_ms":20,"monotonic_ms":10,"kind":"llm_call","request_digest":"d","response":{"text":"answer"}}
        """
        try tape.write(to: run.appendingPathComponent("run.tape"), atomically: true, encoding: .utf8)
    }
}
