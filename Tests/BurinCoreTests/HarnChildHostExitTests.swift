import AcceptanceSupport
@testable import LSPClient
import XCTest
@testable import BurinCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Host termination reaps the active runtime and refuses late launches.
final class HarnChildHostExitTests: XCTestCase {
    override func setUpWithError() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
    }

    override func tearDown() {
        ChildProcessLaunch.resumeLaunchesForTesting()
        super.tearDown()
    }

    func testHostExitReapsABusyHarnChildAndRefusesLateLaunches() async throws {
        try await exerciseBusyHarnChild(closeInput: false)
    }

    func testABusyHarnChildExitsOnItsOwnAfterStdinEOF() async throws {
        try await exerciseBusyHarnChild(closeInput: true)
    }

    func testHostExitReapStopsAChildThatOutlivesStdinEOFAndSIGTERM() throws {
        let process = Process()
        let stdin = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "trap '' TERM; cat >/dev/null; exec sleep 60"]
        process.standardInput = stdin
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try ChildProcessLaunch.launch(process)
        ProcessSignalSupport.isolateInOwnProcessGroup(pid: process.processIdentifier)
        let pid = process.processIdentifier
        defer { if process.isRunning { kill(-pid, SIGKILL); kill(pid, SIGKILL) } }
        XCTAssertTrue(ChildProcessLaunch.liveChildPIDs.contains(pid))

        try stdin.fileHandleForWriting.close()
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(process.isRunning, "negative control: the fixture must outlive stdin EOF")

        let started = Date()
        let killed = ChildProcessLaunch.terminateLiveChildren()
        XCTAssertFalse(process.isRunning)
        XCTAssertEqual(killed, [pid], "a child that ignores SIGTERM must require SIGKILL")
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertFalse(ChildProcessLaunch.liveChildPIDs.contains(pid))
        assertLateLaunchRefused()
    }

    private func exerciseBusyHarnChild(closeInput: Bool) async throws {
        let bin = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("host-exit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pipeline = root.appendingPathComponent("busy.harn")
        let ready = root.appendingPathComponent("busy.started")
        try "fn main(harness: Harness) {\n  harness.fs.write_text(\"busy.started\", \"ready\")\n  harness.clock.sleep_ms(60000)\n}\n"
            .write(to: pipeline, atomically: true, encoding: .utf8)

        let process = Process()
        let stdin = Pipe()
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: bin)
        process.arguments = ["serve", "acp", pipeline.path]
        process.currentDirectoryURL = root
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try ChildProcessLaunch.launch(process)
        // HarnVMBridge isolates its child the same way.
        ProcessSignalSupport.isolateInOwnProcessGroup(pid: process.processIdentifier)
        let pid = process.processIdentifier
        defer { if process.isRunning { kill(-pid, SIGKILL); kill(pid, SIGKILL) } }
        XCTAssertTrue(ChildProcessLaunch.liveChildPIDs.contains(pid), "the launch must be recorded")

        let lines = LineReader(stdout.fileHandleForReading)
        func send(_ json: String) { stdin.fileHandleForWriting.write(Data((json + "\n").utf8)) }
        send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}}"#)
        _ = try XCTUnwrap(lines.next(matching: #""id":1"#, timeout: 20))
        send(#"{"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":"\#(root.path)","environmentPolicy":{"kind":"isolated"}}}"#)
        let created = try XCTUnwrap(lines.next(matching: #""id":2"#, timeout: 20))
        let sessionID = try XCTUnwrap(
            (try JSONSerialization.jsonObject(with: Data(created.utf8)) as? [String: Any])
                .flatMap { $0["result"] as? [String: Any] }?["sessionId"] as? String,
            created
        )
        send(#"{"jsonrpc":"2.0","id":4,"method":"session/set_mode","params":{"sessionId":"\#(sessionID)","modeId":"code"}}"#)
        let modeResponse = try XCTUnwrap(lines.next(matching: #""id":4"#, timeout: 20))
        let modeObject = try JSONSerialization.jsonObject(with: Data(modeResponse.utf8)) as? [String: Any]
        XCTAssertNil(modeObject?["error"], modeResponse)
        send(#"{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"sessionId":"\#(sessionID)","prompt":[{"type":"text","text":"go"}]}}"#)
        let capabilityRequest = try XCTUnwrap(lines.next(matching: #""method":"host/capabilities""#, timeout: 20))
        let capabilityID = try XCTUnwrap(
            (try JSONSerialization.jsonObject(with: Data(capabilityRequest.utf8)) as? [String: Any])?["id"],
            capabilityRequest
        )
        let response = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": capabilityID, "result": [String: Any]()
        ])
        send(try XCTUnwrap(String(bytes: response, encoding: .utf8)))
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while (try? String(contentsOf: ready, encoding: .utf8)) != "ready",
              process.isRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(try String(contentsOf: ready, encoding: .utf8), "ready")
        XCTAssertTrue(process.isRunning, "the pipeline reached its busy period before the reap")

        let started = Date()
        if closeInput {
            try stdin.fileHandleForWriting.close()
            while process.isRunning, Date().timeIntervalSince(started) < 15 {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertFalse(process.isRunning, "a busy Harn child must exit on stdin EOF")
            XCTAssertFalse(ChildProcessLaunch.liveChildPIDs.contains(pid))
            return
        }
        ChildProcessLaunch.terminateLiveChildren()
        XCTAssertFalse(process.isRunning, "the host-exit reap must stop the child")
        XCTAssertLessThan(Date().timeIntervalSince(started), 3, "the reap must stay bounded")
        XCTAssertFalse(ChildProcessLaunch.liveChildPIDs.contains(pid))

        assertLateLaunchRefused()
    }

    private func assertLateLaunchRefused() {
        // A launch that arrives once the reap has begun must not start a child the reap missed.
        let late = Process()
        late.executableURL = URL(fileURLWithPath: "/bin/sleep")
        late.arguments = ["30"]
        XCTAssertThrowsError(try ChildProcessLaunch.launch(late)) { error in
            XCTAssertTrue(error is ChildProcessLaunch.HostIsExiting, "\(error)")
        }
        XCTAssertFalse(late.isRunning)
    }
}

/// Newline-delimited reads from a child's stdout on a background thread.
private final class LineReader: @unchecked Sendable {
    private let lock = NSCondition()
    private var lines: [String] = []

    init(_ handle: FileHandle) {
        Thread.detachNewThread { [self] in
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { return }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = String(bytes: buffer[buffer.startIndex..<newline], encoding: .utf8) ?? ""
                    buffer.removeSubrange(buffer.startIndex...newline)
                    lock.lock()
                    lines.append(line)
                    lock.broadcast()
                    lock.unlock()
                }
            }
        }
    }

    func next(matching needle: String, timeout: TimeInterval) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        lock.lock()
        defer { lock.unlock() }
        while true {
            if let index = lines.firstIndex(where: { $0.contains(needle) }) {
                return lines.remove(at: index)
            }
            guard lock.wait(until: deadline) else { return nil }
        }
    }
}
