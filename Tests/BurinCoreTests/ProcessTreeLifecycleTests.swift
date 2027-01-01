//
//  ProcessTreeLifecycleTests.swift
//  BurinCoreTests
//
//  Coverage for the process-tree lifecycle hardening:
//  - terminal/wait_for_exit drains stdout/stderr concurrently, so a child that
//    writes more than the pipe buffer (~64KB) doesn't deadlock until timeout.
//
//  Foreground `process.exec` timeout/SIGKILL escalation was retired with the
//  Swift foreground spawn path (`runProcessExec`); that behavior now lives in
//  harn-hostlib `run_command` and is covered by harn conformance.
//

import XCTest
@testable import BurinCore

final class ProcessTreeLifecycleTests: XCTestCase {

    private func makeServer() -> HarnHostServer {
        let projectRoot = NSTemporaryDirectory() + "burin-proctree-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: projectRoot) }
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: projectRoot)
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let del = MinimalAgentDelegate()
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        ctx.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        return HarnHostServer(context: ctx, environment: env, delegate: del, pipelineBridge: bridge)
    }

    /// A command emitting ~200KB — comfortably past the ~64KB pipe buffer —
    /// must complete rather than deadlock on a full pipe until the timeout.
    func testTerminalWaitDrainsLargeOutputWithoutDeadlock() async throws {
        let server = makeServer()
        // Without discrete arguments, the pipeline is passed as one shell command.
        let created = server.handleTerminalCreate(params: .object([
            "command": .string("head -c 200000 /dev/zero | tr '\\0' a")
        ]))
        let terminalId = try XCTUnwrap(created.objectValue?["terminalId"]?.stringValue)

        let result = await server.handleTerminalWaitForExit(
            params: .object(["terminalId": .string(terminalId), "timeout": .int(15)])
        )
        let obj = try XCTUnwrap(result.objectValue)
        XCTAssertEqual(obj["timedOut"]?.boolValue, false, "large output must not deadlock into a timeout")
        XCTAssertEqual(obj["exitCode"]?.intValue, 0)
        let stdout = obj["stdout"]?.stringValue ?? ""
        XCTAssertGreaterThanOrEqual(stdout.count, 200_000, "all output must be drained")
    }

    func testTerminalWaitReportsAnAlreadyExitedProcessAtAnExpiredDeadline() async throws {
        let server = makeServer()
        let created = server.handleTerminalCreate(params: .object([
            "command": .string("exit 7")
        ]))
        let terminalId = try XCTUnwrap(created.objectValue?["terminalId"]?.stringValue)
        let process = try XCTUnwrap(HarnHostServer.terminalsLock.withLock {
            HarnHostServer.terminals[terminalId]
        })
        process.waitUntilExit()
        XCTAssertFalse(process.isRunning, "the process must have exited before the terminal wait starts")
        XCTAssertEqual(process.terminationStatus, 7)

        let result = await server.handleTerminalWaitForExit(params: .object([
            "terminalId": .string(terminalId), "timeout": .int(0)
        ]))
        let object = try XCTUnwrap(result.objectValue)
        XCTAssertEqual(object["timedOut"]?.boolValue, false,
                       "a late waiter notification must not turn an observed exit into a timeout")
        XCTAssertEqual(object["exitCode"]?.intValue, 7)
    }

    func testTerminalWaitStillTimesOutAGenuinelyRunningProcess() async throws {
        let server = makeServer()
        let created = server.handleTerminalCreate(params: .object([
            "command": .string("/usr/bin/tail"),
            "args": .array([.string("-f"), .string("/dev/null")])
        ]))
        let terminalId = try XCTUnwrap(created.objectValue?["terminalId"]?.stringValue)
        let process = try XCTUnwrap(HarnHostServer.terminalsLock.withLock {
            HarnHostServer.terminals[terminalId]
        })
        XCTAssertTrue(process.isRunning, "the timeout control must reach a running process")

        let result = await server.handleTerminalWaitForExit(params: .object([
            "terminalId": .string(terminalId), "timeout": .int(0)
        ]))
        let object = try XCTUnwrap(result.objectValue)
        XCTAssertEqual(object["timedOut"]?.boolValue, true)
        XCTAssertEqual(object["exitCode"]?.intValue, -1)
        XCTAssertFalse(process.isRunning, "the timeout must stop its actual child")
    }
}
