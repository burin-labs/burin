//
//  TestbenchReplayStoreTests.swift
//  BurinAppTests
//

import XCTest
@testable import BurinApp

@MainActor
final class TestbenchReplayStoreTests: XCTestCase {
    func testConfigureDiscoversLoadsAndScrubsTape() async throws {
        let root = try makeScratchRoot()
        _ = try writeTapeBundle(projectRoot: root)
        let store = TestbenchReplayStore()
        store.presentationMode = .inspect

        store.configure(projectRoot: root.path)
        await store.waitUntilLoaded()

        XCTAssertEqual(store.tapes.count, 1)
        XCTAssertTrue(store.tapes[0].path.hasSuffix("/.harn-runs/demo/run.tape"))
        XCTAssertEqual(store.loadedTape?.summary.runID, "demo")
        // A run opens on the agent's first model call, not the clock read before it.
        XCTAssertEqual(store.selectedSeq, 1)
        XCTAssertEqual(store.selectedRecord?.kind, "llm_call")

        store.setScrubberProgress(1.0)

        XCTAssertEqual(store.selectedSeq, 3)
        XCTAssertEqual(store.selectedRecord?.kind, "file_delete")
        XCTAssertEqual(store.selectedOverlay.changes.map(\.path), ["doomed.txt", "out.txt"])
    }

    func testAnnotationsAndBranchCommandUseSelectedEvent() async throws {
        let root = try makeScratchRoot()
        _ = try writeTapeBundle(projectRoot: root)
        let store = TestbenchReplayStore()
        store.presentationMode = .inspect

        store.configure(projectRoot: root.path)
        await store.waitUntilLoaded()
        store.selectedSeq = 1
        let command = store.branchCommand()

        XCTAssertEqual(store.selectedAnnotations.map(\.kind), ["marker"])
        XCTAssertTrue(command.contains("BURIN_TESTBENCH_BRANCH_FROM_SEQ=1"))
        XCTAssertTrue(command.contains("BURIN_TESTBENCH_SOURCE_TAPE='"))
        XCTAssertTrue(command.contains("/.harn-runs/demo/run.tape'"))
        XCTAssertTrue(command.contains("harn test-bench run"))
        XCTAssertTrue(command.contains("'scripts/demo.harn'"))
        XCTAssertTrue(command.contains("--emit-tape"))
        XCTAssertTrue(command.contains("-- '--demo'"))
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
            let run = root.appendingPathComponent(".harn-runs/run", isDirectory: true)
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

    @discardableResult
    private func writeTapeBundle(projectRoot: URL) throws -> URL {
        let runRoot = projectRoot.appendingPathComponent(".harn-runs/demo", isDirectory: true)
        try FileManager.default.createDirectory(at: runRoot, withIntermediateDirectories: true)
        let tapeURL = runRoot.appendingPathComponent("run.tape", isDirectory: false)
        let sidecar = URL(fileURLWithPath: tapeURL.path + ".cas", isDirectory: true)
        try FileManager.default.createDirectory(at: sidecar, withIntermediateDirectories: true)
        try "hello overlay\n".write(
            to: sidecar.appendingPathComponent("content-hash"),
            atomically: true,
            encoding: .utf8
        )
        let tape = """
        {"type":"header","version":1,"harn_version":"0.8.11","script_path":"scripts/demo.harn","argv":["--demo"]}
        {"type":"record","seq":0,"virtual_time_ms":10,"monotonic_ms":0,"kind":"clock_read","source":"wall","value_ms":10}
        {"type":"record","seq":1,"virtual_time_ms":20,"monotonic_ms":10,"kind":"llm_call","request_digest":"d","response":{"text":"fixture answer"}}
        {"type":"record","seq":2,"virtual_time_ms":30,"monotonic_ms":20,"kind":"file_write","path":"out.txt","content_hash":"content-hash"}
        {"type":"record","seq":3,"virtual_time_ms":40,"monotonic_ms":30,"kind":"file_delete","path":"doomed.txt"}
        """
        try tape.write(to: tapeURL, atomically: true, encoding: .utf8)

        let annotations = """
        {"type":"header","schema_version":1,"tape_path":"run.tape","harn_version":"0.8.11"}
        {"type":"annotation","id":"ann_marker","event_id":1,"kind":"marker","evidence":"pause here"}
        """
        try annotations.write(
            to: URL(fileURLWithPath: tapeURL.path + ".annotations.jsonl"),
            atomically: true,
            encoding: .utf8
        )
        return tapeURL.resolvingSymlinksInPath()
    }
}
