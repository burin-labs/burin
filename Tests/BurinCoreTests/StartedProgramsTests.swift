#if canImport(Darwin)
@testable import BurinCore
import XCTest

final class StartedProgramsTests: XCTestCase {
    private var started: [Process] = []

    override func tearDown() {
        for process in started where process.isRunning { kill(process.processIdentifier, SIGKILL) }
        started = []
    }

    private func start(_ script: String) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.standardOutput = Pipe()
        try process.run()
        started.append(process)
        return process
    }

    /// What a script printed: the numbers of the programs it started.
    private func numbers(_ process: Process, _ count: Int) throws -> [Int32] {
        let output = try XCTUnwrap(process.standardOutput as? Pipe).fileHandleForReading
        var text = ""
        while text.filter({ $0 == "\n" }).count < count {
            let data = output.availableData
            if data.isEmpty { break }
            text += String(bytes: data, encoding: .utf8) ?? ""
        }
        return text.split(separator: "\n").compactMap { Int32($0) }
    }

    private func isGone(_ pid: Int32) -> Bool {
        let end = Date().addingTimeInterval(5)
        while StartedPrograms.Program(pid) != nil, Date() < end { usleep(20_000) }
        return StartedPrograms.Program(pid) == nil
    }

    func testOnlyWhatAProgramStartedEnds() throws {
        // A program, one below that, and one in a group of its own.
        let root = try start("""
        /bin/sh -c 'sleep 60 & echo $!; wait' & echo $!
        perl -e 'setpgrp(0, 0); $| = 1; print "$$\\n"; exec "sleep", "60"' &
        wait
        """)
        let below = try numbers(root, 3)
        XCTAssertEqual(below.count, 3)
        // Burin's own, for another conversation, and in Burin's own group.
        let bystander = try start("sleep 60 & echo $!; wait")
        let belowBystander = try numbers(bystander, 1)

        StartedPrograms.end(startedBy: try XCTUnwrap(StartedPrograms.Program(root.processIdentifier)))
        for pid in below { XCTAssertTrue(isGone(pid), "\(pid) still runs") }
        for pid in [bystander.processIdentifier] + belowBystander {
            XCTAssertNotNil(StartedPrograms.Program(pid), "a program of another conversation ended")
        }
        XCTAssertTrue(bystander.isRunning)
    }

    func testANumberThatWasGivenToAnotherProgramIsLeftAlone() throws {
        let process = try start("sleep 60 & echo $!; wait")
        let below = try numbers(process, 1)
        let now = try XCTUnwrap(StartedPrograms.Program(process.processIdentifier))
        let before = StartedPrograms.Program(pid: now.pid, started: now.started - 1)
        StartedPrograms.end(before)
        StartedPrograms.end(startedBy: before)
        usleep(200_000)
        XCTAssertTrue(process.isRunning)
        XCTAssertNotNil(StartedPrograms.Program(try XCTUnwrap(below.first)))
    }

    func testBurinNeverEndsItself() throws {
        StartedPrograms.end(try XCTUnwrap(StartedPrograms.Program(getpid())))
    }
}
#endif
