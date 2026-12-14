//
//  CrystallizationShadowRunner.swift
//  BurinCore
//
//  Re-runs `harn crystallize shadow <BUNDLE_DIR>` from the IDE so the
//  reviewer can verify the bundle still passes its shadow comparison
//  against the recorded fixtures (issue #276 acceptance criterion 4).
//
//  The runner delegates the actual process invocation to a swappable
//  `CrystallizationShadowExecuting` so tests can drive the full result
//  surface without spawning `harn`. The default executor uses
//  `HarnVMBridge.findHarnBinary` exactly the way the rest of the IDE does.
//
//  External side effects: invoking the bundled `harn` binary in shadow
//  mode is, by upstream contract, side-effect-free against external
//  systems. The mode replays recorded fixtures only.
//

import Foundation

public struct CrystallizationShadowExecution: Sendable, Equatable {
    public let passed: Bool
    public let comparedTraces: Int
    public let stdout: String
    public let stderr: String
    public let exitCode: Int32

    public init(passed: Bool, comparedTraces: Int, stdout: String, stderr: String, exitCode: Int32) {
        self.passed = passed
        self.comparedTraces = comparedTraces
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
    }
}

public enum CrystallizationShadowRunnerError: Error, LocalizedError, Equatable {
    case bundleDirectoryMissing(String)
    case harnBinaryNotFound
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .bundleDirectoryMissing(let path):
            return "Bundle directory does not exist: \(path)"
        case .harnBinaryNotFound:
            return "Could not locate the bundled harn binary."
        case .launchFailed(let detail):
            return "Could not launch harn crystallize shadow: \(detail)"
        }
    }
}

public protocol CrystallizationShadowExecuting: Sendable {
    /// Run `harn crystallize shadow <bundleDirectory>` and return the
    /// captured stdio plus exit code. Implementations must not throw on
    /// non-zero exits — the caller renders both pass and fail cases.
    func runShadow(bundleDirectory: String) async throws -> CrystallizationShadowProcessResult
}

public struct CrystallizationShadowProcessResult: Sendable, Equatable {
    public let stdout: String
    public let stderr: String
    public let exitCode: Int32

    public init(stdout: String, stderr: String, exitCode: Int32) {
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
    }
}

public struct HarnCLIShadowExecutor: CrystallizationShadowExecuting {
    public init() {}

    public func runShadow(bundleDirectory: String) async throws -> CrystallizationShadowProcessResult {
        guard let binary = HarnVMBridge.findHarnBinary(config: HarnVMConfig()) else {
            throw CrystallizationShadowRunnerError.harnBinaryNotFound
        }
        return try await Self.invoke(binary: binary, bundleDirectory: bundleDirectory)
    }

    static func invoke(binary: String, bundleDirectory: String) async throws -> CrystallizationShadowProcessResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let result = try SubprocessDrain.run(
                        executable: binary,
                        arguments: ["crystallize", "shadow", bundleDirectory],
                        currentDirectory: nil,
                        environment: nil,
                        timeout: nil,
                        standardInput: .inherit
                    )
                    continuation.resume(returning: CrystallizationShadowProcessResult(
                        stdout: result.stdout, stderr: result.stderr, exitCode: result.exitCode
                    ))
                } catch {
                    continuation.resume(
                        throwing: CrystallizationShadowRunnerError.launchFailed(String(describing: error))
                    )
                }
            }
        }
    }
}

public final class CrystallizationShadowRunner: Sendable {
    private let executor: CrystallizationShadowExecuting

    public init(executor: CrystallizationShadowExecuting = HarnCLIShadowExecutor()) {
        self.executor = executor
    }

    public func runShadow(bundleDirectory: String) async throws -> CrystallizationShadowExecution {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: bundleDirectory, isDirectory: &isDir), isDir.boolValue else {
            throw CrystallizationShadowRunnerError.bundleDirectoryMissing(bundleDirectory)
        }
        let raw = try await executor.runShadow(bundleDirectory: bundleDirectory)
        let parsed = Self.parse(stdout: raw.stdout, exitCode: raw.exitCode)
        return CrystallizationShadowExecution(
            passed: parsed.passed,
            comparedTraces: parsed.comparedTraces,
            stdout: raw.stdout,
            stderr: raw.stderr,
            exitCode: raw.exitCode
        )
    }

    /// `harn crystallize shadow` prints a single-line summary of the form
    /// `Shadow replay: bundle=<DIR> candidate_id=<ID> compared=<N> pass=<BOOL>`.
    /// Pass/compared count is derived from that line; if the line is missing
    /// we fall back to exit-code-based pass.
    static func parse(stdout: String, exitCode: Int32) -> (passed: Bool, comparedTraces: Int) {
        let summary = stdout
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .last(where: { $0.contains("Shadow replay:") || $0.contains("compared=") }) ?? ""
        var passed = exitCode == 0
        var compared = 0
        for token in summary.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init) {
            if token.hasPrefix("pass=") {
                let value = token.dropFirst("pass=".count).lowercased()
                passed = (value == "true")
            } else if token.hasPrefix("compared=") {
                let value = token.dropFirst("compared=".count)
                if let n = Int(value) { compared = n }
            }
        }
        return (passed, compared)
    }
}
