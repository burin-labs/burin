//
//  HarnVMBridgeStdinSerializationTests.swift
//  BurinCoreTests
//
//  Regression test for the unsynchronized Harn VM stdin pipe writes.
//  Concurrent off-queue writers (response Tasks, cancel(), sendReminder)
//  must not interleave the bytes of two large NDJSON frames. Pipe writes
//  are atomic only up to PIPE_BUF (512 bytes on macOS), so without
//  serializing every write through the bridge's serial queue, two
//  concurrent >512B JSON-RPC frames corrupt the stream.
//

import XCTest
@testable import BurinCore

/// How often the signal came that ends a process by default.
nonisolated(unsafe) private var closedPipeSignals: Int32 = 0

final class HarnVMBridgeStdinSerializationTests: XCTestCase {
    override func tearDown() {
        ProviderRegistry.shared.resetToBundledCatalog()
        super.tearDown()
    }

    func testQueuedEmissionCannotBeOvertakenByAnOffQueueWriter() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("harn-stdin-order-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pipeline = directory.appendingPathComponent("test.harn")
        let script = directory.appendingPathComponent("fake-harn.py")
        let log = directory.appendingPathComponent("stdin.jsonl")
        try "pipeline test() { }\n".write(to: pipeline, atomically: true, encoding: .utf8)
        try fakeHarnScript().write(to: script, atomically: true, encoding: .utf8)
        let vm = fakeHarnBridge(script: script, log: log)
        defer { vm.close() }
        try await vm.start(pipelinePath: pipeline.path, task: "test", projectRoot: directory.path)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        vm.serialQueue.async {
            entered.signal()
            release.wait()
            vm.sendNotification(method: "session/remind", params: .object(["body": .string("queued-first")]))
        }
        let reached = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: entered.wait(timeout: .now() + 5) == .success)
            }
        }
        XCTAssertTrue(reached, "the serial producer must actually reach its barrier")
        vm.sendNotification(method: "session/remind", params: .object(["body": .string("off-queue-second")]))
        release.signal()
        let bodies = try await reminderBodies(in: log, count: 2)
        XCTAssertEqual(bodies, ["queued-first", "off-queue-second"],
                       "an already-queued cancel must not be overtaken by a later host response")
        vm.close()
        _ = await vm.waitForExit()
    }

    /// The app turns this signal off when it starts. Any other process with a
    /// bridge, such as a test alone in its own, ended at the first late answer.
    func testAnAnswerToAProgramThatNoLongerReadsDoesNotEndThisProcess() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-stdin-closed-")
        try """
        import json, os, sys, time

        def send(message):
            sys.stdout.write(json.dumps({"jsonrpc": "2.0", **message}) + "\\n")
            sys.stdout.flush()

        for line in sys.stdin:
            message = json.loads(line)
            if message.get("method") == "session/prompt":
                os.close(0)
                send({"id": 1, "method": "host/call", "params": {
                    "sessionId": "test-session", "name": "late",
                    "promptCorrelation": {"messageId": message["params"].get("messageId")}}})
                time.sleep(60)
            if "id" in message:
                send({"id": message["id"], "result": {"sessionId": "test-session"}})
        """.write(to: files.script, atomically: true, encoding: .utf8)
        // For a folder that is not trusted, Burin first asks Git about it, and that turns the signal off too.
        let vm = makeHarnTestBridge(binaryPath: "/usr/bin/python3", config: HarnVMConfig(
            timeoutSeconds: 60, launchArgumentsPrefix: [files.script.path], folderIsTrusted: true
        ))
        let asked = expectation(description: "the program asks")
        vm.onRequest = { _ in
            asked.fulfill()
            return .null
        }

        closedPipeSignals = 0
        signal(SIGPIPE) { _ in closedPipeSignals += 1 }
        defer { ProcessSignalSupport.ignoreSIGPIPE() }
        let reply = Task { try await vm.start(pipelinePath: files.pipeline.path, task: "test", projectRoot: files.directory.path) }
        await fulfillment(of: [asked], timeout: 30)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(vm.isRunning, "the program has to be there, with its end closed")
        vm.cancel()
        _ = await vm.waitForExit()
        _ = try? await reply.value
        XCTAssertEqual(closedPipeSignals, 0, "a write would have ended this process")
    }

    /// Fire many large reminder notifications from concurrent threads and
    /// assert every NDJSON frame the bridge wrote to the VM stdin pipe is
    /// intact valid JSON, with every distinct body recovered. Each frame is
    /// padded well past macOS's 512-byte PIPE_BUF so an unserialized write(2)
    /// would interleave bytes and corrupt the stream. Fails before the fix
    /// (corrupt/garbled lines and/or lost frames); passes after, because all
    /// writes are funneled through the bridge serial queue.
    func testConcurrentLargeNotificationsDoNotCorruptStdinStream() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-stdin-serialize-")

        let vm = fakeHarnBridge(script: files.script, log: files.log)
        try await vm.start(pipelinePath: files.pipeline.path, task: "test", projectRoot: files.directory.path)

        // Each reminder frame is ~4 KB — far above the 512-byte PIPE_BUF that
        // bounds atomic pipe writes — and carries a unique 6-digit index so a
        // lost or shredded frame is detectable.
        let writerCount = 64
        let padding = String(repeating: "x", count: 4000)
        DispatchQueue.concurrentPerform(iterations: writerCount) { index in
            let marker = String(format: "reminder-%06d", index)
            _ = vm.sendReminder(spec: ReminderSpec(
                contentOrigin: .host,
                body: "\(marker)-\(padding)"
            ))
        }

        // Wait until all reminder frames have landed in the stdin log.
        let recoveredBodies = try await reminderBodies(in: files.log, count: writerCount)

        // 1) Every non-empty line the bridge wrote must be intact valid JSON.
        //    Interleaved/torn writes surface here as a decode failure.
        let text = try String(contentsOf: files.log, encoding: .utf8)
        for line in text.split(separator: "\n") {
            let lineData = Data(line.utf8)
            XCTAssertNoThrow(
                try JSONSerialization.jsonObject(with: lineData),
                "Corrupt (interleaved) NDJSON line on the VM stdin stream: \(line.prefix(80))"
            )
        }

        // 2) Every distinct reminder body must be present and uncorrupted.
        let recoveredMarkers = Set(recoveredBodies.compactMap { $0.split(separator: "-").prefix(2).joined(separator: "-") })
        let expectedMarkers = Set((0..<writerCount).map { String(format: "reminder-%06d", $0) })
        XCTAssertEqual(recoveredMarkers, expectedMarkers, "Missing or corrupted reminder frames")

        vm.cancel()
        _ = await vm.waitForExit()
    }

    /// Poll the fake-harn stdin log until `count` `session/remind` notification
    /// bodies are present, returning the recovered bodies.
    private func reminderBodies(in log: URL, count: Int) async throws -> [String] {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let bodies = try readReminderBodies(in: log)
            if bodies.count >= count {
                return bodies
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return try readReminderBodies(in: log)
    }

    private func readReminderBodies(in log: URL) throws -> [String] {
        guard let data = try? Data(contentsOf: log),
              let text = String(data: data, encoding: .utf8) else {
            return []
        }
        return text.split(separator: "\n").compactMap { line in
            let lineData = Data(line.utf8)
            guard let object = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  object["method"] as? String == "session/remind",
                  let params = object["params"] as? [String: Any],
                  let body = params["body"] as? String else {
                return nil
            }
            return body
        }
    }
}
