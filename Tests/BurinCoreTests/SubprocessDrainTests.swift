@testable import BurinCore
import Foundation
import XCTest

final class SubprocessDrainTests: XCTestCase {
    func testCaptureDistinguishesSignalOneFromExitOne() throws {
        for signalled in [false, true] {
            let body = signalled ? """
            signal.pthread_sigmask(signal.SIG_UNBLOCK, [signal.SIGHUP])
            signal.signal(signal.SIGHUP, signal.SIG_DFL)
            os.kill(os.getpid(), signal.SIGHUP)
            """ : "sys.exit(1)"
            let fixture = try SubprocessCaptureFixture(body: body)
            defer { fixture.remove() }
            let result = try SubprocessDrain.capture(
                executable: fixture.executable.path, arguments: [],
                currentDirectory: nil, environment: nil, timeout: 2
            ).get()
            XCTAssertEqual(result.exitCode, 1)
            XCTAssertEqual(result.terminationReason, signalled ? .uncaughtSignal : .exit)
            fixture.assertWatchdogDidNotFire()
        }
    }

    #if canImport(Darwin)
    func testAProgramThatTookTooLongEndsWithEverythingItStarted() throws {
        let result = SubprocessDrain.capture(
            executable: "/bin/sh",
            arguments: ["-c", "sleep 60 >/dev/null & echo $!; perl -e 'setpgrp(0, 0); exec \"sleep\", \"60\"' >/dev/null & echo $!; wait"],
            currentDirectory: nil, environment: nil, timeout: 1
        )
        guard case .failure(let failure) = result, case .timedOut = failure.error else { return XCTFail("\(result)") }
        let started = failure.output.stdout.split(separator: "\n").compactMap { Int32($0) }
        XCTAssertEqual(started.count, 2)
        for pid in started {
            let end = Date().addingTimeInterval(5)
            while kill(pid, 0) == 0, Date() < end { usleep(20_000) }
            XCTAssertEqual(kill(pid, 0), -1, "\(pid) still runs")
            kill(pid, SIGKILL)
        }
    }
    #endif

    func testNilEnvironmentInheritsWhileExplicitEmptyEnvironmentDoesNot() throws {
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["PATH"])
        XCTAssertFalse(path.isEmpty, "The inherited environment control must be measured")
        let fixture = try SubprocessCaptureFixture(body: """
        sys.stdout.write(os.environ.get("PATH", "<absent>"))
        """)
        defer { fixture.remove() }

        for (environment, expected) in [(nil as [String: String]?, path), ([:], "<absent>")] {
            let result = try SubprocessDrain.run(
                executable: fixture.executable.path,
                arguments: [],
                currentDirectory: nil,
                environment: environment,
                timeout: 2
            )
            XCTAssertEqual(result.exitCode, 0)
            XCTAssertEqual(result.stdout, expected)
            fixture.assertWatchdogDidNotFire()
        }
    }

    func testRawOutputPreservesBytesWhileDiscardingRealStderr() throws {
        let fixture = try SubprocessCaptureFixture(body: """
        assert sys.argv[1:] == ["argument with spaces"]
        assert os.environ["CAPTURE_FIXTURE"] == "known-value"
        assert os.path.exists("cwd-control")
        assert sys.stdin.buffer.read() == b""
        os.write(1, bytes([255, 0, 65]))
        sys.stderr.write("x" * 262144)
        sys.stderr.flush()
        os.write(1, b"after-stderr")
        sys.exit(7)
        """)
        defer { fixture.remove() }
        try Data().write(to: fixture.directory.appendingPathComponent("cwd-control"))
        var environment = ProcessInfo.processInfo.environment
        environment["CAPTURE_FIXTURE"] = "known-value"

        let result = try SubprocessDrain.run(
            executable: fixture.executable.path,
            arguments: ["argument with spaces"],
            currentDirectory: fixture.directory.path,
            environment: environment,
            timeout: 2,
            outputMode: .discardStderr
        )

        XCTAssertEqual(result.exitCode, 7)
        XCTAssertEqual(result.stdoutData, Data([255, 0, 65]) + Data("after-stderr".utf8))
        XCTAssertEqual(result.stdout, "", "Invalid UTF-8 keeps the existing text fallback")
        XCTAssertTrue(result.stderrData.isEmpty)
        XCTAssertEqual(result.stderr, "")
    }

    func testCaptureRetainsRawOutputOnTimeout() throws {
        let fixture = try SubprocessCaptureFixture(body: """
        os.write(1, bytes([255, 0, 65]))
        sys.stderr.write("timeout-diagnostic")
        sys.stderr.flush()
        threading.Event().wait()
        """)
        defer { fixture.remove() }

        let result = SubprocessDrain.capture(
            executable: fixture.executable.path,
            arguments: [],
            currentDirectory: nil,
            environment: nil,
            timeout: 1
        )
        guard case let .failure(failure) = result, case .timedOut = failure.error else {
            return XCTFail("Expected timeout, got \(result)")
        }
        XCTAssertEqual(failure.output.stdoutData, Data([255, 0, 65]))
        XCTAssertEqual(failure.output.stdout, "")
        XCTAssertEqual(failure.output.stderrData, Data("timeout-diagnostic".utf8))
    }

    func testCaptureReportsLaunchFailureWithoutInventingOutput() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let result = SubprocessDrain.capture(
            executable: missing.path,
            arguments: [],
            currentDirectory: nil,
            environment: nil,
            timeout: 1
        )
        guard case let .failure(failure) = result, case let .launchFailed(message) = failure.error else {
            return XCTFail("Expected launch failure, got \(result)")
        }
        XCTAssertFalse(message.isEmpty)
        XCTAssertEqual(failure.output.exitCode, -1)
        XCTAssertTrue(failure.output.stdoutData.isEmpty)
        XCTAssertTrue(failure.output.stderrData.isEmpty)
    }

    func testCaptureDrainsLargeStderrWhileFeedingStdinWithoutDeadline() throws {
        let input = String(repeating: "input", count: 64 * 1024)
        let result = try SubprocessDrain.capture(
            executable: "/bin/sh",
            arguments: ["-c", "head -c 262144 /dev/zero >&2; cat; exit 7"],
            currentDirectory: FileManager.default.currentDirectoryPath,
            environment: ProcessInfo.processInfo.environment,
            timeout: nil,
            standardInput: .data(Data(input.utf8))
        ).get()
        XCTAssertEqual(result.exitCode, 7)
        XCTAssertEqual(result.stdout, input)
        XCTAssertEqual(result.stderr.utf8.count, 262144)
    }

    func testCombinedCapturePreservesStreamOrder() throws {
        let result = try SubprocessDrain.capture(
            executable: "/bin/sh",
            arguments: ["-c", "printf first; printf second >&2; printf third"],
            currentDirectory: FileManager.default.currentDirectoryPath,
            environment: ProcessInfo.processInfo.environment,
            timeout: 2,
            outputMode: .combined
        ).get()
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout, "firstsecondthird")
        XCTAssertEqual(result.stderr, "")
    }

    func testCaptureRetainsOutputOnTimeout() {
        let result = SubprocessDrain.capture(
            executable: "/bin/sh",
            arguments: ["-c", "printf progress; printf diagnostic >&2; exec /bin/sleep 5"],
            currentDirectory: FileManager.default.currentDirectoryPath,
            environment: ProcessInfo.processInfo.environment,
            timeout: 1
        )
        guard case .failure(let failure) = result, case .timedOut = failure.error else {
            return XCTFail("Expected timeout, got \(result)")
        }
        XCTAssertEqual(failure.output.stdout, "progress")
        XCTAssertEqual(failure.output.stderr, "diagnostic")
    }

    func testAssembledSandboxBypassIsRejectedBeforeLaunching() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("ran")
        let flag = ["--no", "sandbox"].joined(separator: "-")
        XCTAssertThrowsError(try SubprocessDrain.run(
            executable: "/bin/sh",
            arguments: ["-c", "printf reached > \"$1\"", flag, marker.path],
            currentDirectory: directory.path,
            environment: ProcessInfo.processInfo.environment,
            timeout: 2
        )) { error in
            guard case .unreviewedSandboxBypass = error as? SubprocessDrainError else {
                return XCTFail("Expected bypass refusal, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        // The same child and marker are reachable when no bypass is requested.
        let permitted = try SubprocessDrain.run(
            executable: "/bin/sh",
            arguments: ["-c", "printf reached > \"$1\"", "control", marker.path],
            currentDirectory: directory.path,
            environment: ProcessInfo.processInfo.environment,
            timeout: 2
        )
        XCTAssertEqual(permitted.exitCode, 0)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "reached")
    }

    func testDefaultReaderCapturesBothStreams() throws {
        let result = try SubprocessDrain.run(
            executable: "/bin/sh",
            arguments: ["-c", "printf stdout; printf stderr >&2"],
            currentDirectory: FileManager.default.currentDirectoryPath,
            environment: ProcessInfo.processInfo.environment,
            timeout: 2
        )

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout, "stdout")
        XCTAssertEqual(result.stderr, "stderr")
    }

    /// Callers block a Swift concurrency thread per child. With one child per
    /// core, every such thread is blocked at once, and the readers must still run.
    /// A single round can start its readers before the last thread blocks, so
    /// this runs several.
    func testReadersRunWhileEveryConcurrencyThreadIsBlocked() async {
        let width = ProcessInfo.processInfo.activeProcessorCount
        for round in 1...20 {
            let outputs = await withTaskGroup(of: String.self) { group in
                for _ in 0..<width {
                    group.addTask(priority: .userInitiated) {
                        do {
                            return try SubprocessDrain.run(
                                executable: "/bin/sh",
                                arguments: ["-c", "printf ok"],
                                currentDirectory: nil,
                                environment: nil,
                                timeout: 30
                            ).stdout
                        } catch {
                            return error.localizedDescription
                        }
                    }
                }
                return await group.reduce(into: [String]()) { $0.append($1) }
            }
            guard outputs == Array(repeating: "ok", count: width) else {
                return XCTFail("Round \(round): \(Set(outputs))")
            }
        }
    }

    func testChildClosingStdinDuringWriteDoesNotTerminateHost() throws {
        let result = try SubprocessDrain.run(
            executable: "/bin/sh",
            arguments: ["-c", "exec 0<&-; exit 0"],
            currentDirectory: FileManager.default.currentDirectoryPath,
            environment: ProcessInfo.processInfo.environment,
            timeout: 2,
            standardInput: .data(Data(repeating: 0x61, count: 8 * 1024 * 1024))
        )

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout, "")
        XCTAssertEqual(result.stderr, "")
    }

    func testThrowingReadFailureReturnsTypedStreamError() throws {
        let executable = "/usr/bin/true"

        XCTAssertThrowsError(
            try SubprocessDrain.run(
                executable: executable,
                arguments: [],
                currentDirectory: FileManager.default.currentDirectoryPath,
                environment: ProcessInfo.processInfo.environment,
                timeout: 2,
                outputReader: { stream, handle in
                    guard stream == .stdout else {
                        return try handle.readToEnd() ?? Data()
                    }

                    let unreadableHandle = Pipe().fileHandleForReading
                    try unreadableHandle.close()
                    return try unreadableHandle.readToEnd() ?? Data()
                }
            )
        ) { error in
            guard case let .outputReadFailed(stream, command, message) = error as? SubprocessDrainError else {
                return XCTFail("Expected a typed output read failure, got \(error)")
            }
            XCTAssertEqual(stream, .stdout)
            XCTAssertEqual(command, executable)
            XCTAssertFalse(message.isEmpty)
        }
    }

    func testProcessTimeoutPrecedesRecordedReadFailure() throws {
        XCTAssertThrowsError(
            try SubprocessDrain.run(
                executable: "/bin/sleep",
                arguments: ["2"],
                currentDirectory: FileManager.default.currentDirectoryPath,
                environment: ProcessInfo.processInfo.environment,
                timeout: 0.05,
                outputReader: { stream, handle in
                    if stream == .stdout {
                        throw TestReadError.unreadable
                    }
                    return try handle.readToEnd() ?? Data()
                }
            )
        ) { error in
            guard case let .timedOut(seconds, command) = error as? SubprocessDrainError else {
                return XCTFail("Expected timeout precedence, got \(error)")
            }
            XCTAssertEqual(seconds, 0.05)
            XCTAssertEqual(command, "/bin/sleep 2")
        }
    }

    func testOutputDrainTimeoutPrecedesLateReadFailure() throws {
        XCTAssertThrowsError(
            try SubprocessDrain.run(
                executable: "/usr/bin/true",
                arguments: [],
                currentDirectory: FileManager.default.currentDirectoryPath,
                environment: ProcessInfo.processInfo.environment,
                timeout: 2,
                outputReader: { stream, handle in
                    if stream == .stdout {
                        Thread.sleep(forTimeInterval: 1.2)
                        throw TestReadError.unreadable
                    }
                    return try handle.readToEnd() ?? Data()
                }
            )
        ) { error in
            guard case let .outputDrainTimedOut(command) = error as? SubprocessDrainError else {
                return XCTFail("Expected output-drain timeout precedence, got \(error)")
            }
            XCTAssertEqual(command, "/usr/bin/true")
        }
    }
}

private enum TestReadError: Error {
    case unreadable
}
