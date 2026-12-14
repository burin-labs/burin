//
//  TestbenchHarness.swift
//  AcceptanceSupport
//
//  Swift wrapper for `harn test-bench run`. Gives Swift tests the same
//  hermetic substrate the upstream CLI exposes: paused virtual clock,
//  replayed/recorded LLM responses, copy-on-write FS overlay, recorded or
//  WASI-sandboxed subprocesses, and deny-by-default network egress.
//
//  The harness is intentionally thin — every option maps one-for-one onto a
//  `harn test-bench run` flag. Tests construct `TestbenchOptions`, run a
//  `.harn` script, and inspect the structured result.
//
//  Reference: harn docs/src/dev/testbench.md, docs/src/dev/tape-format.md.
//

import Foundation
#if canImport(XCTest)
import XCTest
#endif

import BurinCore

// MARK: - Options

/// Configuration for one `harn test-bench run` invocation. Mirrors the CLI
/// flag surface so changes there are reflected here directly.
public struct TestbenchOptions: Sendable {
    /// Pin the unified mock clock to this UNIX-epoch millisecond value. When
    /// `nil` the CLI default (2026-01-01T00:00:00Z) applies.
    public var startAtMs: Int64?

    /// `true` → `--clock paused` (the default). `false` → `--clock real`,
    /// which skips the mock-clock layer entirely.
    public var clockPaused: Bool

    /// Path to a JSONL fixture replayed into `llm_call(...)`. Same format
    /// `harn run --llm-mock` and `harn test-bench --llm-fixture` consume.
    public var llmFixturePath: String?

    /// Path that recorded LLM responses are written to. Mutually exclusive
    /// with `llmFixturePath` at the CLI level.
    public var llmRecordPath: String?

    /// Mount a copy-on-write FS overlay rooted here. Reads pass through;
    /// writes stay in memory (and surface in `result.diff`).
    public var fsOverlayRoot: String?

    /// Path to a prior `--process-record` tape to replay against this run.
    public var processReplayPath: String?

    /// Path to record subprocess invocations into for a future replay.
    public var processRecordPath: String?

    /// Directory of WASI (`wasm32-wasi`) modules to sandbox subprocess
    /// invocations through.
    public var processWasiDir: String?

    /// `--emit-tape <path>`: unified event tape (clock reads, LLM calls,
    /// FS writes, subprocess spawns).
    public var emitTapePath: String?

    /// `--emit-diff <path>`: unified-style diff of overlay FS writes.
    /// Requires `fsOverlayRoot`.
    public var emitDiffPath: String?

    /// `true` (default) → `--network deny`. `false` → `--network real`.
    public var networkDeny: Bool

    /// Hosts/CIDRs to allowlist for outbound traffic. Only effective with
    /// `networkDeny == true`.
    public var allowedHosts: [String]

    /// `paused-tokio` (default) or `des`. `des` produces bit-exact tape
    /// replays for scripts that stay within the DES-safe primitive set.
    public var runtime: TestbenchRuntime

    /// Positional script arguments passed after `--`.
    public var argv: [String]

    /// Extra environment variables for the child process. Layered over
    /// `ProcessInfo.processInfo.environment`.
    public var extraEnvironment: [String: String]

    /// Operational hang backstop for the subprocess. Semantic testbench runs
    /// share `TestProcessRunner`'s completion policy; latency tests must opt
    /// into a claim-specific timeout explicitly.
    public var timeout: TimeInterval

    public init(
        startAtMs: Int64? = nil,
        clockPaused: Bool = true,
        llmFixturePath: String? = nil,
        llmRecordPath: String? = nil,
        fsOverlayRoot: String? = nil,
        processReplayPath: String? = nil,
        processRecordPath: String? = nil,
        processWasiDir: String? = nil,
        emitTapePath: String? = nil,
        emitDiffPath: String? = nil,
        networkDeny: Bool = true,
        allowedHosts: [String] = [],
        runtime: TestbenchRuntime = .pausedTokio,
        argv: [String] = [],
        extraEnvironment: [String: String] = [:],
        timeout: TimeInterval = TestProcessRunner.semanticSubprocessTimeout
    ) {
        self.startAtMs = startAtMs
        self.clockPaused = clockPaused
        self.llmFixturePath = llmFixturePath
        self.llmRecordPath = llmRecordPath
        self.fsOverlayRoot = fsOverlayRoot
        self.processReplayPath = processReplayPath
        self.processRecordPath = processRecordPath
        self.processWasiDir = processWasiDir
        self.emitTapePath = emitTapePath
        self.emitDiffPath = emitDiffPath
        self.networkDeny = networkDeny
        self.allowedHosts = allowedHosts
        self.runtime = runtime
        self.argv = argv
        self.extraEnvironment = extraEnvironment
        self.timeout = timeout
    }
}

public enum TestbenchRuntime: String, Sendable {
    case pausedTokio = "paused-tokio"
    case des
}

/// Fully normalized child-process request owned by the Swift wrapper.
/// Contract tests inspect this value without launching Harn; live behavior is
/// exercised separately in the subprocess-integration lane.
public struct TestbenchInvocation: Sendable {
    public let executableURL: URL
    public let arguments: [String]
    public let environment: [String: String]
    public let timeout: TimeInterval
}

// MARK: - Result

public struct TestbenchResult: Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    /// Lines parsed from `--emit-tape` (NDJSON: one header + zero or more
    /// records). `nil` when `emitTapePath` was not set.
    public let tapeLines: [String]?
    /// Path passed via `emitTapePath`, retained for callers that want to
    /// re-read the raw file or its CAS sidecar.
    public let tapePath: String?
    /// Unified diff body parsed from `--emit-diff`. `nil` when not set.
    public let overlayDiff: String?

    public var succeeded: Bool { exitCode == 0 }

    /// Convenience: every tape record after the header line.
    public var tapeRecords: [String] {
        guard let lines = tapeLines, lines.count > 1 else { return [] }
        return Array(lines.dropFirst())
    }
}

// MARK: - Errors

public enum TestbenchHarnessError: LocalizedError {
    case harnBinaryNotFound
    case scriptMissing(String)
    case launchFailed(String)
    case timedOut(TimeInterval)
    case tapeUnreadable(String)

    public var errorDescription: String? {
        switch self {
        case .harnBinaryNotFound:
            return "Could not locate the harn binary. Set BURIN_HARN_BINARY or run ./scripts/fetch-harn.sh."
        case .scriptMissing(let path):
            return "Testbench script not found: \(path)"
        case .launchFailed(let reason):
            return "Failed to launch harn test-bench run: \(reason)"
        case .timedOut(let seconds):
            return "harn test-bench run timed out after \(Int(seconds))s."
        case .tapeUnreadable(let path):
            return "Failed to read emitted tape at \(path)."
        }
    }
}

// MARK: - Harness

/// Thin wrapper over `harn test-bench run`. Reuses BurinCore's bundled
/// harn binary discovery so tests pick up the same runtime the agent uses.
public final class TestbenchHarness {
    private let binaryPath: String

    /// Discover the harn binary using BurinCore's standard search order.
    /// Returns `nil` when no binary is available, letting callers `throw
    /// XCTSkip(...)` cleanly instead of hard-failing.
    public static func locate(config: HarnVMConfig = HarnVMConfig()) -> String? {
        HarnVMBridge.findHarnBinary(config: config)
    }

    public init(binaryPath: String) {
        self.binaryPath = binaryPath
    }

    /// Convenience initializer that uses the standard binary search order
    /// and throws when no `harn` binary is available.
    public convenience init(config: HarnVMConfig = HarnVMConfig()) throws {
        guard let path = TestbenchHarness.locate(config: config) else {
            throw TestbenchHarnessError.harnBinaryNotFound
        }
        self.init(binaryPath: path)
    }

    /// Run `scriptPath` under `harn test-bench run` with the requested
    /// options. Returns the structured result; never throws on a non-zero
    /// script exit (callers assert on `exitCode` or `succeeded`).
    public func run(scriptPath: String, options: TestbenchOptions = .init()) throws -> TestbenchResult {
        guard FileManager.default.fileExists(atPath: scriptPath) else {
            throw TestbenchHarnessError.scriptMissing(scriptPath)
        }

        let invocation = invocation(scriptPath: scriptPath, options: options)
        let result: TestProcessResult
        do {
            result = try TestProcessRunner.run(
                executableURL: invocation.executableURL,
                arguments: invocation.arguments,
                environment: invocation.environment,
                timeout: invocation.timeout
            )
        } catch TestProcessError.timedOut(_) {
            throw TestbenchHarnessError.timedOut(options.timeout)
        } catch TestProcessError.launchFailed(let message) {
            throw TestbenchHarnessError.launchFailed(message)
        } catch {
            throw TestbenchHarnessError.launchFailed(error.localizedDescription)
        }

        var tapeLines: [String]?
        if let tapePath = options.emitTapePath {
            guard let body = try? String(contentsOfFile: tapePath, encoding: .utf8) else {
                throw TestbenchHarnessError.tapeUnreadable(tapePath)
            }
            tapeLines = body.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        }

        var overlayDiff: String?
        if let diffPath = options.emitDiffPath,
           let body = try? String(contentsOfFile: diffPath, encoding: .utf8) {
            overlayDiff = body
        }

        return TestbenchResult(
            exitCode: result.exitCode,
            stdout: result.stdout,
            stderr: result.stderr,
            tapeLines: tapeLines,
            tapePath: options.emitTapePath,
            overlayDiff: overlayDiff
        )
    }

    // MARK: - Argument assembly

    /// Normalize typed options into the one child-process contract consumed by
    /// `run`. This boundary is intentionally side-effect free so the required
    /// unit-test lane can verify every projected flag without spawning Harn.
    public func invocation(
        scriptPath: String,
        options: TestbenchOptions = .init()
    ) -> TestbenchInvocation {
        TestbenchInvocation(
            executableURL: URL(fileURLWithPath: binaryPath),
            arguments: buildArguments(scriptPath: scriptPath, options: options),
            environment: mergedEnvironment(extra: options.extraEnvironment),
            timeout: options.timeout
        )
    }

    private func buildArguments(scriptPath: String, options: TestbenchOptions) -> [String] {
        var args: [String] = ["test-bench", "run"]
        args += ["--clock", options.clockPaused ? "paused" : "real"]
        if let startAt = options.startAtMs {
            args += ["--start-at", String(startAt)]
        }
        if let fixture = options.llmFixturePath {
            args += ["--llm-fixture", fixture]
        }
        if let record = options.llmRecordPath {
            args += ["--llm-record", record]
        }
        if let overlay = options.fsOverlayRoot {
            args += ["--fs-overlay", overlay]
        }
        if let replay = options.processReplayPath {
            args += ["--process-replay", replay]
        }
        if let record = options.processRecordPath {
            args += ["--process-record", record]
        }
        if let wasi = options.processWasiDir {
            args += ["--process-wasi", wasi]
        }
        if let tape = options.emitTapePath {
            args += ["--emit-tape", tape]
        }
        if let diff = options.emitDiffPath {
            args += ["--emit-diff", diff]
        }
        args += ["--network", options.networkDeny ? "deny" : "real"]
        for host in options.allowedHosts {
            args += ["--allow-host", host]
        }
        if options.runtime != .pausedTokio {
            args += ["--runtime", options.runtime.rawValue]
        }
        args.append(scriptPath)
        if !options.argv.isEmpty {
            args.append("--")
            args.append(contentsOf: options.argv)
        }
        return args
    }

    private func mergedEnvironment(extra: [String: String]) -> [String: String] {
        // Force the read-heavy LLM cache off by default: the cache writes to
        // a sqlite file under the project root, which persists across the
        // two replay runs that drive the bench's byte-identical tape
        // determinism check. With caching active, the second run hits the
        // cache and elides the LLM call recorded by the first, breaking
        // determinism. Callers can opt back in by passing
        // `BURIN_CACHE_DISABLE` explicitly in `extraEnvironment`.
        var env = ProcessInfo.processInfo.environment
        env["BURIN_CACHE_DISABLE"] = "1"
        for (key, value) in extra {
            env[key] = value
        }
        return env
    }

}

#if canImport(XCTest)
public extension TestbenchHarness {
    static func makeScratchDir(
        label: String,
        in packageRoot: URL,
        teardownOn testCase: XCTestCase
    ) throws -> URL {
        // Stage scratch dirs inside the repo (under `.build/`, gitignored
        // by SwiftPM) so they fall under the harn project's workspace
        // roots. Since Harn v0.8.35 the default filesystem sandbox
        // resolves workspace_roots from the nearest `harn.toml` walking
        // up from the script's parent, then falls back to cwd. With
        // scratch in `NSTemporaryDirectory()` the bench script's writes
        // into its own scratch dir trip HARN-CAP-201; keeping scratch
        // under `.build/` keeps every write inside the workspace without
        // needing a sandbox carve-out.
        let url = packageRoot
            .appendingPathComponent(".build", isDirectory: true)
            .appendingPathComponent("testbench-scratch", isDirectory: true)
            .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        testCase.addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}
#endif
