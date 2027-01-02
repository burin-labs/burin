//
//  TestbenchReplayStoreTests.swift
//  BurinAppTests
//

import BurinCore
import XCTest
@testable import BurinApp

@MainActor
final class TestbenchReplayStoreTests: XCTestCase {
    func testConfigureFindsTheRunAndOpensItsFirstModelCall() async throws {
        let root = try makeScratchRoot()
        try writeRun(in: TestbenchTapeDiscovery.folder(projectRoot: root.path).appendingPathComponent("demo"))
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

    /// Delete takes one run of this project for good, and nothing a link or a
    /// deeper folder leads to, nor a run whose process is still at work. Then it
    /// has the runtime remove unused copies.
    func testDeleteTakesOnlyARunDirectlyInThisProjectsFolder() async throws {
        let files = FileManager.default
        let scratch = try makeScratchRoot()
        let calls = scratch.appendingPathComponent("calls"), runtime = scratch.appendingPathComponent("runtime")
        try "#!/bin/sh\necho \"$@\" >> '\(calls.path)'\n".write(to: runtime, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runtime.path)
        let settings = ["BURIN_HOME": scratch.appendingPathComponent("home").path,
                        HarnVMBridge.burinRuntimeOverrideEnv: runtime.path]
        let previous = settings.keys.map { ($0, ProcessInfo.processInfo.environment[$0]) }
        for (key, value) in settings { setenv(key, value, 1) }
        defer {
            for (key, value) in previous {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }

        let project = scratch.appendingPathComponent("project"), other = scratch.appendingPathComponent("other")
        let elsewhere = scratch.appendingPathComponent("elsewhere")
        for directory in [project, other] { try files.createDirectory(at: directory, withIntermediateDirectories: true) }
        let folder = TestbenchTapeDiscovery.folder(projectRoot: project.path)
        // Nothing below may reach a run outside this test's own folder.
        guard folder.path.hasPrefix(scratch.path + "/") else { return XCTFail("\(folder.path) is outside the test") }
        for run in [folder.appendingPathComponent("demo"), folder.appendingPathComponent("group/deep"), elsewhere] {
            try writeRun(in: run)
        }
        try files.createSymbolicLink(at: folder.appendingPathComponent("linked"), withDestinationURL: elsewhere)
        // Another project's whole folder is a link to this one's.
        let linkedFolder = TestbenchTapeDiscovery.folder(projectRoot: other.path)
        try files.createSymbolicLink(at: linkedFolder, withDestinationURL: folder)
        XCTAssertNil(TestbenchTapeDiscovery.deletableRun(
            tapePath: linkedFolder.appendingPathComponent("demo/run.tape").path, projectRoot: other.path))

        // The demo run is under way: its process holds the lock on its project copy.
        let copy = scratch.appendingPathComponent("copy"), demo = folder.appendingPathComponent("demo")
        try files.createDirectory(at: copy, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [
            "schema": "burin.studio_run.v1", "task": "Demo", "mode": "agent", "workspace": ["storage_root": copy.path]
        ] as [String: Any]).write(to: demo.appendingPathComponent(StudioRunFile.fileName))
        let lease = open(copy.appendingPathComponent("workspace.lease").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        XCTAssertEqual(flock(lease, LOCK_EX | LOCK_NB), 0)

        let store = TestbenchReplayStore()
        store.configure(projectRoot: project.path)
        await store.waitUntilLoaded()
        let underWay = try XCTUnwrap(store.tapes.first { $0.runID == "demo" })
        XCTAssertTrue(underWay.isRunning)
        for refused in ["demo", "linked", "group/deep"] {
            let tape = folder.appendingPathComponent(refused).appendingPathComponent("run.tape")
            await store.deleteRun(TestbenchTapeSummary(url: tape)) { XCTFail("\(refused) counts as deleted") }
            XCTAssertNotNil(store.lastError, refused)
            XCTAssertTrue(files.fileExists(atPath: tape.path), refused)
        }
        XCTAssertFalse(files.fileExists(atPath: calls.path))

        // Its process ended without a result, as when a run breaks off.
        close(lease)
        store.refresh()
        let brokenOff = try XCTUnwrap(store.tapes.first { $0.runID == "demo" })
        XCTAssertFalse(brokenOff.isRunning)
        XCTAssertNil(brokenOff.studioResult)
        var deletions = 0
        await store.deleteRun(brokenOff) { deletions += 1 }
        XCTAssertEqual(deletions, 1)
        await store.waitUntilLoaded()
        XCTAssertNil(store.lastError)
        XCTAssertFalse(files.fileExists(atPath: folder.appendingPathComponent("demo").path))
        XCTAssertEqual(store.tapes.map(\.runID), ["deep"])
        XCTAssertEqual(try String(contentsOf: calls, encoding: .utf8), "headless agent --remove-unused-copies\n")
    }

    private func makeScratchRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-testbench-replay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func writeRun(in run: URL) throws {
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        let tape = """
        {"type":"header","version":1,"harn_version":"0.8.11","script_path":"scripts/demo.harn","argv":["--demo"]}
        {"type":"record","seq":0,"virtual_time_ms":10,"monotonic_ms":0,"kind":"clock_read","source":"wall","value_ms":10}
        {"type":"record","seq":1,"virtual_time_ms":20,"monotonic_ms":10,"kind":"llm_call","request_digest":"d","response":{"text":"answer"}}
        """
        try tape.write(to: run.appendingPathComponent("run.tape"), atomically: true, encoding: .utf8)
    }
}
