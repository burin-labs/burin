import XCTest
@testable import BurinCore

final class LightweightPipelineRunnerTests: XCTestCase {
    override func tearDown() {
        ProviderRegistry.shared.resetToBundledCatalog()
        super.tearDown()
    }

    func testReturnsCapturedResultAfterPromptFailure() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lightweight-result-transport-\(UUID().uuidString)", isDirectory: true)
        let pipelines = directory.appendingPathComponent(".burin/pipelines", isDirectory: true)
        let executable = directory.appendingPathComponent("fake-harn.py")
        try FileManager.default.createDirectory(
            at: pipelines,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        // The transport chooses the `result` case from the actual pipeline
        // argv. Its host/call uses the same runtime.set_result wire request
        // that HarnHostServer dispatches into LightweightPipelineRunner's
        // registered host.runtime.set_result callback.
        for name in ["result", "empty", "no-result", "process-error", "exit-initialize", "exit-catalog", "exit-session", "exit-late", "exit-held"] {
            try "pipeline default(harness: Harness) { }\n".write(
                to: pipelines.appendingPathComponent("\(name).harn"),
                atomically: true,
                encoding: .utf8
            )
        }
        try lightweightResultTransportScript().write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let environmentKey = "BURIN_HARN_BINARY"
        let previousBinary = ProcessInfo.processInfo.environment[environmentKey]
        XCTAssertEqual(setenv(environmentKey, executable.path, 1), 0)
        defer {
            if let previousBinary {
                _ = setenv(environmentKey, previousBinary, 1)
            } else {
                _ = unsetenv(environmentKey)
            }
        }

        let runner = LightweightPipelineRunner(
            projectRoot: directory.path,
            extraEnvironment: ["BURIN_SKIP_KEYCHAIN": "1"],
            workspaceTrust: .trusted
        )
        let captured = try await runner.run(pipeline: "result", timeout: 5)
        XCTAssertEqual(
            captured,
            #"{"attempted":1,"ok":true,"usage":{"input_tokens":3,"output_tokens":2}}"#,
            "a runtime.set_result received before session/prompt fails must remain authoritative"
        )

        do {
            _ = try await runner.run(pipeline: "empty", timeout: 5)
            XCTFail("prompt failure without runtime.set_result must throw its diagnostic")
        } catch HarnVMError.rpcError(let code, let message, _) {
            XCTAssertEqual(code, -32001)
            XCTAssertEqual(message, "prompt failed after result dispatch")
        }

        do {
            _ = try await runner.run(pipeline: "missing", timeout: 5)
            XCTFail("a missing pipeline must be distinguishable from an empty result")
        } catch HarnVMError.pipelineNotFound(let pipeline) {
            XCTAssertEqual(pipeline, "missing")
        }

        let empty = try await runner.run(pipeline: "no-result", timeout: 5)
        XCTAssertNil(empty, "a successful prompt without a result remains distinct from failure")

        do {
            _ = try await runner.run(pipeline: "process-error", timeout: 5)
            XCTFail("a failed VM must preserve its exit code and stderr")
        } catch HarnVMError.processExitedWithError(let code, let stderr) {
            XCTAssertEqual(code, 2)
            XCTAssertTrue(stderr.contains("fixture pipeline failed before result"), stderr)
        }

        for (name, method) in [
            ("exit-initialize", "initialize"), ("exit-catalog", "_harn/providerCatalog"), ("exit-session", "session/new"),
            ("exit-late", "session/new"), ("exit-held", "session/new")
        ] {
            do {
                _ = try await runner.run(pipeline: name, timeout: 5)
                XCTFail("a runtime exit while awaiting \(method) must fail")
            } catch HarnVMError.processExitedWithError(let code, let stderr) {
                XCTAssertEqual(code, 2)
                XCTAssertTrue(stderr.contains("fixture request exited before reply"), stderr)
                XCTAssertTrue(stderr.contains("awaiting \(method)"), "the pending request must survive process exit: \(stderr)")
            } catch {
                XCTFail("the original process failure while awaiting \(method) was replaced: \(error)")
            }
        }
    }

    /// A caption request whose task is cancelled mid-prompt must stop its VM
    /// promptly, not leave it running until the runner timeout (bc#9482).
    func testCancellationStopsTheChild() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lightweight-cancellation-\(UUID().uuidString)", isDirectory: true)
        let pipelines = directory.appendingPathComponent(".burin/pipelines", isDirectory: true)
        let executable = directory.appendingPathComponent("fake-harn.py")
        let promptReached = directory.appendingPathComponent("prompt-reached")
        let cancelReceived = directory.appendingPathComponent("cancel-received")
        try FileManager.default.createDirectory(
            at: pipelines,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try "pipeline default(harness: Harness) { }\n".write(
            to: pipelines.appendingPathComponent("cancel.harn"),
            atomically: true,
            encoding: .utf8
        )
        try lightweightResultTransportScript().write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let environmentKey = "BURIN_HARN_BINARY"
        let previousBinary = ProcessInfo.processInfo.environment[environmentKey]
        XCTAssertEqual(setenv(environmentKey, executable.path, 1), 0)
        defer {
            if let previousBinary {
                _ = setenv(environmentKey, previousBinary, 1)
            } else {
                _ = unsetenv(environmentKey)
            }
        }

        let projectRoot = directory.path
        let environment = [
            "BURIN_SKIP_KEYCHAIN": "1",
            "BURIN_TEST_PROMPT_REACHED": promptReached.path,
            "BURIN_TEST_CANCEL_RECEIVED": cancelReceived.path
        ]
        // The runner timeout is far above the bound asserted below, so a
        // child left running until the watchdog fires fails the test.
        let cancelledRun = Task.detached {
            try await LightweightPipelineRunner(
                projectRoot: projectRoot,
                extraEnvironment: environment,
                workspaceTrust: .trusted
            ).run(pipeline: "cancel", timeout: 30)
        }
        let deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: promptReached.path), Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let childPID = try XCTUnwrap(
            Int32(String(contentsOf: promptReached, encoding: .utf8)),
            "the fake runtime must reach session/prompt before the run is cancelled"
        )
        let cancellationStarted = ProcessInfo.processInfo.systemUptime
        cancelledRun.cancel()
        do {
            _ = try await cancelledRun.value
            XCTFail("a cancelled run must propagate cancellation")
        } catch is CancellationError {
            // The child teardown assertions below distinguish cancellation
            // from an abandoned process that eventually hits its deadline.
        }
        XCTAssertLessThan(
            ProcessInfo.processInfo.systemUptime - cancellationStarted,
            5,
            "a cancelled run must not wait for the runner timeout"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: cancelReceived.path),
            "cancellation must reach the runtime as session/cancel"
        )
        errno = 0
        XCTAssertEqual(kill(childPID, 0), -1, "the runner must return only after its child exits")
        XCTAssertEqual(errno, ESRCH)
    }
}

/// Its error output stays open after the exit: for its last words, or held for no reason.
private let exitLeavingAChild = #"""
    def exit_leaving_a_child(late):
        parent = os.getpid()
        if not late:
            print("fixture request exited before reply", file=sys.stderr, flush=True)
        if os.fork() == 0:
            while os.getppid() == parent:
                time.sleep(0.01)
            if late:
                time.sleep(0.2)
                print("fixture request exited before reply", file=sys.stderr, flush=True)
            else:
                held_until = time.time() + 30
                while os.path.exists(__file__) and time.time() < held_until:
                    time.sleep(0.05)
        os._exit(2)
    """#

private func lightweightResultTransportScript() -> String {
    #"""
    #!/usr/bin/python3
    import json
    import os
    import sys
    import time

    result_value = '{"attempted":1,"ok":true,"usage":{"input_tokens":3,"output_tokens":2}}'
    pipeline = sys.argv[-1].rsplit('/', 1)[-1]

    def send(value):
        print(json.dumps(value), flush=True)

    def mark(variable, text):
        if variable in os.environ:
            # The test polls for the file, so it must appear with its content.
            path = os.environ[variable]
            with open(path + ".tmp", "w") as marker:
                marker.write(text)
            os.replace(path + ".tmp", path)

    \#(exitLeavingAChild)

    for line in iter(sys.stdin.readline, ""):
        message = json.loads(line)
        method = message.get("method")
        request_id = message.get("id")

        exit_at = {"exit-initialize.harn": "initialize", "exit-catalog.harn": "_harn/providerCatalog", "exit-session.harn": "session/new"}
        if pipeline in exit_at and method == exit_at[pipeline]:
            print("fixture request exited before reply", file=sys.stderr, flush=True)
            sys.exit(2)

        if method == "session/new" and pipeline in ("exit-late.harn", "exit-held.harn"):
            exit_leaving_a_child(late=pipeline == "exit-late.harn")

        if method == "initialize":
            send({"jsonrpc": "2.0", "id": request_id, "result": {}})
        elif method == "_harn/providerCatalog":
            send({"jsonrpc": "2.0", "id": request_id,
                  "error": {"code": -32000, "message": "catalog unavailable in fixture"}})
        elif method == "session/new":
            send({"jsonrpc": "2.0", "id": request_id, "result": {"sessionId": "fixture"}})
        elif method == "session/set_mode":
            send({"jsonrpc": "2.0", "id": request_id, "result": {}})
        elif method == "session/prompt":
            if pipeline == "no-result.harn":
                send({"jsonrpc": "2.0", "id": request_id, "result": {"stopReason": "end_turn"}})
                continue
            if pipeline == "process-error.harn":
                print("fixture pipeline failed before result", file=sys.stderr, flush=True)
                sys.exit(2)
            if pipeline == "cancel.harn":
                # Stay mid-prompt until the host cancels, the way a model
                # call in flight does.
                mark("BURIN_TEST_PROMPT_REACHED", str(os.getpid()))
                for pending in iter(sys.stdin.readline, ""):
                    if json.loads(pending).get("method") == "session/cancel":
                        mark("BURIN_TEST_CANCEL_RECEIVED", "received")
                        break
                break
            if pipeline == "result.harn":
                send({"jsonrpc": "2.0", "id": "fixture-result-call",
                      "method": "host/call",
                      "params": {"name": "runtime.set_result", "args": {"text": result_value}}})
                while True:
                    reply = json.loads(sys.stdin.readline())
                    if reply.get("id") == "fixture-result-call":
                        break
            send({"jsonrpc": "2.0", "id": request_id,
                  "error": {"code": -32001, "message": "prompt failed after result dispatch"}})
        elif method == "session/cancel":
            break
        elif request_id is not None:
            send({"jsonrpc": "2.0", "id": request_id,
                  "error": {"code": -32601, "message": "fixture method not implemented"}})
    """#
}
