//
//  HarnVMBridgeStderrFilterTests.swift
//  BurinCoreTests
//
//  Default Burin launches keep routine Harn ACP lifecycle/info off process
//  stderr; verbose opt-in restores the full redacted stream. Warnings/errors
//  stay visible either way.
//

import Foundation
import XCTest
@testable import BurinCore

final class HarnVMBridgeStderrFilterTests: XCTestCase {

    override func tearDown() {
        ProviderRegistry.shared.resetToBundledCatalog()
        super.tearDown()
    }

    func testDefaultFilterSuppressesACPLifecycleReadyLine() {
        let line = "[harn] ACP workflow server ready on stdio"
        XCTAssertEqual(
            HarnVMBridge.harnStderrEmission(for: line, verbose: false),
            .unifiedLog(line)
        )
        XCTAssertFalse(HarnVMBridge.shouldMirrorHarnStderrLine(line, verbose: false))
    }

    func testDefaultFilterSuppressesStructuredInfoLines() {
        let line = "[INFO] [acp] session opened"
        XCTAssertFalse(HarnVMBridge.shouldMirrorHarnStderrLine(line, verbose: false))
    }

    func testDefaultFilterKeepsHarnWarnings() {
        let line = "[harn] warning: filesystem watch unavailable: boom"
        XCTAssertEqual(
            HarnVMBridge.harnStderrEmission(for: line, verbose: false),
            .processStderr(line)
        )
        XCTAssertTrue(HarnVMBridge.shouldMirrorHarnStderrLine(line, verbose: false))
    }

    func testDefaultFilterKeepsHarnErrors() {
        let line = "[harn] error: orchestrator harness error: boom"
        XCTAssertTrue(HarnVMBridge.shouldMirrorHarnStderrLine(line, verbose: false))
    }

    func testDefaultFilterKeepsUnrecognizedFailureText() {
        let line = "thread 'main' panicked at 'ACP transport failed'"
        XCTAssertTrue(HarnVMBridge.shouldMirrorHarnStderrLine(line, verbose: false))
    }

    func testDefaultFilterDoesNotSuppressNonHarnServerReadyFailures() {
        let line = "[ERROR] [runtime] failed while waiting for server ready handshake"
        XCTAssertEqual(
            HarnVMBridge.harnStderrEmission(for: line, verbose: false),
            .processStderr(line)
        )
    }

    func testVerboseOptInMirrorsLifecycleReadyLine() {
        let line = "[harn] ACP workflow server ready on stdio"
        XCTAssertEqual(
            HarnVMBridge.harnStderrEmission(for: line, verbose: true),
            .processStderr(line)
        )
        XCTAssertTrue(HarnVMBridge.shouldMirrorHarnStderrLine(line, verbose: true))
    }

    func testVerboseFlagFromBurinHarnStderrVerbose() {
        XCTAssertTrue(
            HarnVMBridge.isVerboseHarnStderrMirroringEnabled(
                environment: ["BURIN_HARN_STDERR_VERBOSE": "1"]
            )
        )
        XCTAssertFalse(
            HarnVMBridge.isVerboseHarnStderrMirroringEnabled(
                environment: ["BURIN_HARN_STDERR_VERBOSE": "0"]
            )
        )
    }

    func testVerboseFlagFromStartupAndDebugLogLevel() {
        XCTAssertTrue(
            HarnVMBridge.isVerboseHarnStderrMirroringEnabled(
                environment: ["BURIN_VERBOSE_STARTUP": "1"]
            )
        )
        XCTAssertTrue(
            HarnVMBridge.isVerboseHarnStderrMirroringEnabled(
                environment: ["HARN_LOG_LEVEL": "debug"]
            )
        )
        XCTAssertFalse(
            HarnVMBridge.isVerboseHarnStderrMirroringEnabled(
                environment: ["HARN_LOG_LEVEL": "warn"]
            )
        )
    }

    func testDefaultHarnLogLevelInjectsWarnWhenUnset() {
        let resolved = HarnVMBridge.withDefaultHarnLogLevel([:])
        XCTAssertEqual(resolved["HARN_LOG_LEVEL"], "warn")
    }

    func testDefaultHarnLogLevelPreservesExplicitLevel() {
        let resolved = HarnVMBridge.withDefaultHarnLogLevel([
            "HARN_LOG_LEVEL": "info"
        ])
        XCTAssertEqual(resolved["HARN_LOG_LEVEL"], "info")
    }

    func testDefaultHarnLogLevelSkippedWhenVerbose() {
        let resolved = HarnVMBridge.withDefaultHarnLogLevel([
            "BURIN_HARN_STDERR_VERBOSE": "1"
        ])
        XCTAssertNil(resolved["HARN_LOG_LEVEL"])
    }

    /// A long session's steady warnings used to fill a 16 MiB buffer that killed the runtime.
    func testStderrKeepsABoundedTailAndCrashTextEndsWithTheReason() throws {
        let chunk = Data(String(repeating: "[harn] warning: steady\n", count: 1000).utf8)
        var buffer = Data()
        for _ in 0..<(HarnVMBridge.stderrTailBytes / chunk.count + 2) {
            buffer = HarnVMBridge.stderrTail(buffer + chunk)
        }
        buffer = HarnVMBridge.stderrTail(buffer + Data("thread 'main' panicked\n".utf8))
        XCTAssertLessThanOrEqual(buffer.count, HarnVMBridge.stderrTailBytes)
        let retained = try XCTUnwrap(String(data: buffer, encoding: .utf8))
        XCTAssertTrue(retained.hasPrefix("[harn] warning: steady"), "the cut lands on a line")

        let text = HarnVMBridge.exitFailureText(stderr: retained, reason: "Harn VM exited before responding")
        let lines = text.split(separator: "\n")
        XCTAssertEqual(lines.count, 21)
        XCTAssertEqual(lines.suffix(2), ["thread 'main' panicked", "Harn VM exited before responding"])
        XCTAssertEqual(HarnVMBridge.exitFailureText(stderr: "", reason: "gone"), "gone")
    }

    func testRedactionStillAppliesBeforeFilterDecision() {
        let dirty = "[harn] warning: Authorization: sk-ant-secret-token leaked"
        let clean = HarnVMBridge.redactSensitiveHeaders(dirty)
        XCTAssertFalse(clean.contains("sk-ant-secret-token"))
        XCTAssertTrue(HarnVMBridge.shouldMirrorHarnStderrLine(clean, verbose: false))
    }

    func testBridgeLaunchMirrorsWarningButSuppressesLifecycleByDefault() async throws {
        try await withQuietHarnStderrEnvironment {
            let captured = LockedStderrCapture()
            let token = StandardErrorOutput.installWriter { captured.append($0) }
            defer { token.restoreOnce() }

            let vm = try await startFakeHarnEmittingLifecycleAndWarning()
            defer {
                vm.cancel()
            }

            let hostStderr = try await captured.waitUntil {
                $0.contains("synthetic-warning-6081")
            }
            XCTAssertTrue(
                hostStderr.contains("[harn-vm] [harn] warning: synthetic-warning-6081"),
                "expected mirrored warning, got:\n\(hostStderr)"
            )
            XCTAssertFalse(
                hostStderr.contains("ACP workflow server ready"),
                "lifecycle ready noise should stay off process stderr by default:\n\(hostStderr)"
            )
            // Full stream remains available for diagnostics/error paths.
            XCTAssertTrue(vm.stderrOutput.contains("ACP workflow server ready"))
            XCTAssertTrue(vm.stderrOutput.contains("synthetic-warning-6081"))
        }
    }

    func testBridgeLaunchVerboseOptInRestoresLifecycleMirror() async throws {
        try await withQuietHarnStderrEnvironment {
            let captured = LockedStderrCapture()
            let token = StandardErrorOutput.installWriter { captured.append($0) }
            defer { token.restoreOnce() }

            // Opt-in via launch extraEnvironment so the bridge snapshot (not
            // only ambient ProcessInfo) restores the full redacted stream.
            let vm = try await startFakeHarnEmittingLifecycleAndWarning(
                extraEnvironment: ["BURIN_HARN_STDERR_VERBOSE": "1"]
            )
            defer { vm.cancel() }

            let hostStderr = try await captured.waitUntil {
                $0.contains("ACP workflow server ready") && $0.contains("synthetic-warning-6081")
            }
            XCTAssertTrue(hostStderr.contains("ACP workflow server ready"))
            XCTAssertTrue(hostStderr.contains("synthetic-warning-6081"))
        }
    }

    private func startFakeHarnEmittingLifecycleAndWarning(
        extraEnvironment: [String: String] = [:]
    ) async throws -> HarnVMBridge {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("harn-stderr-filter-\(UUID().uuidString)", isDirectory: true)
        let pipeline = directory.appendingPathComponent("test.harn")
        let script = directory.appendingPathComponent("fake-harn.py")
        let log = directory.appendingPathComponent("stdin.jsonl")

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try "pipeline test() { }\n".write(to: pipeline, atomically: true, encoding: .utf8)

        let scriptSource = """
        import sys
        print("[harn] ACP workflow server ready on stdio", file=sys.stderr, flush=True)
        print("[harn] warning: synthetic-warning-6081", file=sys.stderr, flush=True)
        """ + "\n" + fakeHarnScript()
        try scriptSource.write(to: script, atomically: true, encoding: .utf8)

        var environment = ["BURIN_FAKE_HARN_LOG": log.path]
        for (key, value) in extraEnvironment {
            environment[key] = value
        }
        let vm = makeHarnTestBridge(
            binaryPath: "/usr/bin/python3",
            config: HarnVMConfig(
                timeoutSeconds: 10,
                launchArgumentsPrefix: [script.path],
                extraEnvironment: environment
            )
        )
        try await vm.start(pipelinePath: pipeline.path, task: "test", projectRoot: directory.path)
        return vm
    }

    private func withQuietHarnStderrEnvironment(
        _ body: () async throws -> Void
    ) async throws {
        let keys = ["BURIN_HARN_STDERR_VERBOSE", "BURIN_VERBOSE_STARTUP", "HARN_LOG_LEVEL"]
        var previous: [String: String?] = [:]
        for key in keys {
            previous[key] = getenv(key).map { String(cString: $0) }
            unsetenv(key)
        }
        defer {
            for key in keys {
                switch previous[key] {
                case .some(.some(let value)):
                    setenv(key, value, 1)
                case .some(.none), .none:
                    unsetenv(key)
                }
            }
        }
        try await body()
    }

    /// `waitForExit()` must not return before every byte the child wrote has
    /// been captured. The bridge owns its pipe reader threads and joins them on
    /// the exit path precisely so this is deterministic; a reader whose
    /// lifetime is owned by Foundation's dispatch source instead can still have
    /// bytes in flight when the process is reaped, which is how the last line
    /// of a failing VM's diagnostics used to go missing.
    func testStderrCaptureIsCompleteWhenWaitForExitReturns() async throws {
        let lineCount = 400
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("harn-stderr-drain-\(UUID().uuidString)", isDirectory: true)
        let script = directory.appendingPathComponent("noisy-harn.py")
        let pipeline = directory.appendingPathComponent("test.harn")
        let log = directory.appendingPathComponent("stdin.jsonl")

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try "pipeline test() { }\n".write(to: pipeline, atomically: true, encoding: .utf8)
        // Writes a numbered warning per line — warnings survive the default
        // quiet filter — and exits immediately, so the last lines are still in
        // the pipe when the process is reaped.
        try """
        import sys
        for index in range(\(lineCount)):
            sys.stderr.write("[harn] warning: drain probe %d\\n" % index)
        sys.stderr.flush()
        """.write(to: script, atomically: true, encoding: .utf8)

        let vm = fakeHarnBridge(script: script, log: log)
        try? await vm.start(pipelinePath: pipeline.path, task: "test", projectRoot: directory.path)
        _ = await vm.waitForExit()

        XCTAssertFalse(vm.hasActivePipeReaders)
        let captured = vm.stderrOutput
        XCTAssertTrue(
            captured.contains("drain probe 0"),
            "first stderr line must be captured"
        )
        XCTAssertTrue(
            captured.contains("drain probe \(lineCount - 1)"),
            "the child's final stderr line must be captured before waitForExit returns"
        )
    }
}

private final class LockedStderrCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [String] = []

    func append(_ chunk: String) {
        lock.lock()
        chunks.append(chunk)
        lock.unlock()
    }

    func snapshot() -> String {
        lock.lock()
        defer { lock.unlock() }
        return chunks.joined()
    }

    func waitUntil(
        timeoutSeconds: TimeInterval = 3,
        _ predicate: (String) -> Bool
    ) async throws -> String {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            let text = snapshot()
            if predicate(text) {
                return text
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return snapshot()
    }
}
