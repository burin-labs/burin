//
//  StudioRunProcessTests.swift
//  BurinAppTests
//

import XCTest
import AcceptanceSupport
@testable import BurinApp

@MainActor
final class StudioRunProcessTests: XCTestCase {
    private static let call = #"{"type":"record","seq":1,"kind":{"kind":"llm_call","request_digest":"a"}}"#
    private static let clock = #"{"type":"record","seq":2,"kind":{"kind":"clock_read"}}"#

    /// A long run is not read again every second: only the added lines are, and
    /// a line that is still being written counts once it is complete.
    func testTheCounterReadsOnlyWhatWasAdded() throws {
        let tape = try makeTemporaryDirectory(prefix: "counter").appendingPathComponent("run.tape")
        let waiting = RecordedCallCounter(tape: tape).reading()
        XCTAssertEqual(waiting.calls, 0, "a recording that is not there yet has no calls")

        let first = "\(Self.call)\n\(Self.clock)\n"
        try (first + Self.call.prefix(20)).write(to: tape, atomically: false, encoding: .utf8)
        let started = waiting.reading()
        XCTAssertEqual(started.calls, 1)
        XCTAssertEqual(started.offset, UInt64(first.utf8.count))

        // The part already read is overwritten, so reading it again would lose the first call.
        let file = try FileHandle(forUpdating: tape)
        try file.write(contentsOf: Data(repeating: 0x20, count: first.utf8.count))
        try file.seekToEnd()
        try file.write(contentsOf: Data((Self.call.dropFirst(20) + "\n" + Self.call + "\n").utf8))
        try file.close()
        XCTAssertEqual(started.reading().calls, 3)
    }

    func testARunReportsItsCallsItsOutputAndHowItEnded() async throws {
        let root = try makeTemporaryDirectory(prefix: "run-process")
        let directory = root.appendingPathComponent("run", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Stands in for the runtime: names its arguments, records one call, and fails once the call was seen.
        let binary = root.appendingPathComponent("runtime")
        try """
        #!/bin/sh
        echo "$*"
        echo '\(Self.call)' > '\(directory.path)/run.tape'
        while [ ! -e '\(root.path)/seen' ]; do sleep 0.1; done
        exit 3
        """.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let run = StudioRunProcess(binary: binary.path, projectRoot: root.path, directory: directory,
                                   arguments: ["--task", "Fix it"])
        var reported: [Int] = []
        let ending = await run.run { calls in
            reported.append(calls)
            FileManager.default.createFile(atPath: root.appendingPathComponent("seen").path, contents: nil)
        }
        XCTAssertEqual(reported, [1])
        XCTAssertEqual(ending.exitCode, 3)
        XCTAssertFalse(ending.stopped)
        XCTAssertEqual(ending.output, "headless --project \(root.path) --print-json agent --record-tape \(directory.path) --task Fix it")
    }
}
