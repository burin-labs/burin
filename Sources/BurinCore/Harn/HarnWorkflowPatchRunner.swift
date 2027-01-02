//
//  HarnWorkflowPatchRunner.swift
//  BurinCore
//
//  Thin wrapper around `harn workflow patch {validate,apply,preview}`.
//  Mirrors `HarnWorkflowPreviewRunner`: the launcher is injectable so
//  unit tests run without spawning the harn binary, and the real
//  launcher drains pipes asynchronously to avoid the Foundation
//  pipe-fill deadlock.
//
//  IMPORTANT: `harn workflow patch validate` exits with status 1 when
//  the report's `valid: false` (e.g. capability ceiling widening or
//  apply errors). The runner deserializes the report regardless, so
//  callers can render the structured diagnostics; only a hard error
//  (non-zero exit AND empty stdout) surfaces as `commandFailed`.
//

import Foundation

public enum HarnWorkflowPatchRunnerError: Error, Equatable, LocalizedError {
    case harnBinaryNotFound
    case bundleNotFound(String)
    case patchNotFound(String)
    case parentCeilingNotFound(String)
    case processLaunchFailed(String)
    case commandTimedOut(String)
    case commandFailed(exitCode: Int32, stderr: String)
    case invalidReportJSON(String)
    case applyOutputMissing(String)

    public var errorDescription: String? {
        switch self {
        case .harnBinaryNotFound:
            return "Could not locate the harn binary. Run ./scripts/fetch-harn.sh or set BURIN_HARN_BINARY."
        case let .bundleNotFound(path):
            return "Workflow bundle not found: \(path)"
        case let .patchNotFound(path):
            return "Workflow patch not found: \(path)"
        case let .parentCeilingNotFound(path):
            return "Parent capability policy not found: \(path)"
        case let .processLaunchFailed(message):
            return "Failed to launch harn workflow patch: \(message)"
        case let .commandTimedOut(command):
            return "Timed out running \(command)"
        case let .commandFailed(exitCode, stderr):
            return stderr.isEmpty
                ? "harn workflow patch exited \(exitCode)"
                : "harn workflow patch exited \(exitCode): \(stderr)"
        case let .invalidReportJSON(message):
            return "Failed to parse harn workflow patch JSON: \(message)"
        case let .applyOutputMissing(path):
            return "harn workflow patch apply did not produce output bundle at \(path)"
        }
    }
}

public final class HarnWorkflowPatchRunner: Sendable {
    public typealias Launcher = @Sendable (HarnWorkflowPreviewRunner.LaunchInvocation) throws
        -> HarnWorkflowPreviewRunner.LaunchOutcome

    private let launcher: Launcher

    public init(launcher: Launcher? = nil) {
        self.launcher = launcher ?? HarnWorkflowPreviewRunner.defaultLauncher
    }

    /// Run `harn workflow patch validate --bundle ... --patch ...`. Decodes
    /// the report regardless of exit code (Harn flags `valid: false` via
    /// exit 1 when the patch widens the parent ceiling, but the structured
    /// payload is still on stdout).
    public func validate(
        bundlePath: String,
        patchPath: String,
        parentCeilingPath: String? = nil,
        projectRoot: String,
        config: HarnVMConfig = HarnVMConfig(),
        timeout: TimeInterval = 10
    ) throws -> HarnWorkflowPatchValidationReport {
        let invocation = try buildInvocation(spec: InvocationSpec(
            action: "validate",
            bundlePath: bundlePath,
            patchPath: patchPath,
            parentCeilingPath: parentCeilingPath,
            extraArguments: [],
            projectRoot: projectRoot,
            config: config,
            timeout: timeout
        ))
        return try runAndDecodeReport(invocation: invocation)
    }

    /// Run `harn workflow patch apply --bundle ... --patch ... --out ...`.
    /// The Harn CLI writes the resulting bundle to `outputBundlePath` and
    /// prints the same `WorkflowPatchValidationReport` on stdout. The
    /// runner refuses to apply when Harn reports widening — even when
    /// `--parent-ceiling` is omitted, because `widening` already reflects
    /// internal consistency checks (e.g. autonomy-tier floor violations).
    @discardableResult
    public func apply(
        bundlePath: String,
        patchPath: String,
        outputBundlePath: String,
        parentCeilingPath: String? = nil,
        projectRoot: String,
        config: HarnVMConfig = HarnVMConfig(),
        timeout: TimeInterval = 10
    ) throws -> HarnWorkflowPatchApplyResult {
        let absoluteOutputPath = resolvePath(outputBundlePath, relativeTo: projectRoot)
        let outputParent = (absoluteOutputPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(
            atPath: outputParent,
            withIntermediateDirectories: true
        )
        let invocation = try buildInvocation(spec: InvocationSpec(
            action: "apply",
            bundlePath: bundlePath,
            patchPath: patchPath,
            parentCeilingPath: parentCeilingPath,
            extraArguments: ["--out", absoluteOutputPath],
            projectRoot: projectRoot,
            config: config,
            timeout: timeout
        ))
        let report = try runAndDecodeReport(invocation: invocation)
        let outputExists = FileManager.default.fileExists(atPath: absoluteOutputPath)
        if report.valid, !outputExists {
            // Harn promises an output file on success; treat the missing
            // file as a runner-side bug rather than a usage error so
            // tests catch regressions.
            throw HarnWorkflowPatchRunnerError.applyOutputMissing(absoluteOutputPath)
        }
        return HarnWorkflowPatchApplyResult(
            report: report,
            outputBundlePath: outputExists ? absoluteOutputPath : nil
        )
    }

    private struct InvocationSpec {
        let action: String
        let bundlePath: String
        let patchPath: String
        let parentCeilingPath: String?
        let extraArguments: [String]
        let projectRoot: String
        let config: HarnVMConfig
        let timeout: TimeInterval
    }

    private func buildInvocation(spec: InvocationSpec) throws -> HarnWorkflowPreviewRunner.LaunchInvocation {
        try WorkspaceTrustStore.shared.requireProjectPrograms(in: spec.projectRoot)
        guard let binaryPath = HarnVMBridge.findHarnBinary(config: spec.config) else {
            throw HarnWorkflowPatchRunnerError.harnBinaryNotFound
        }

        let resolvedBundle = resolvePath(spec.bundlePath, relativeTo: spec.projectRoot)
        guard FileManager.default.fileExists(atPath: resolvedBundle) else {
            throw HarnWorkflowPatchRunnerError.bundleNotFound(spec.bundlePath)
        }
        let resolvedPatch = resolvePath(spec.patchPath, relativeTo: spec.projectRoot)
        guard FileManager.default.fileExists(atPath: resolvedPatch) else {
            throw HarnWorkflowPatchRunnerError.patchNotFound(spec.patchPath)
        }

        var arguments: [String] = [
            "workflow", "patch", spec.action,
            "--bundle", resolvedBundle,
            "--patch", resolvedPatch
        ]
        if let parentCeilingPath = spec.parentCeilingPath {
            let resolvedParent = resolvePath(parentCeilingPath, relativeTo: spec.projectRoot)
            guard FileManager.default.fileExists(atPath: resolvedParent) else {
                throw HarnWorkflowPatchRunnerError.parentCeilingNotFound(parentCeilingPath)
            }
            arguments.append(contentsOf: ["--parent-ceiling", resolvedParent])
        }
        arguments.append(contentsOf: spec.extraArguments)
        arguments.append("--json")

        return HarnWorkflowPreviewRunner.LaunchInvocation(
            executable: binaryPath,
            arguments: arguments,
            currentDirectory: spec.projectRoot,
            timeout: spec.timeout
        )
    }

    private func runAndDecodeReport(
        invocation: HarnWorkflowPreviewRunner.LaunchInvocation
    ) throws -> HarnWorkflowPatchValidationReport {
        let result: HarnWorkflowPreviewRunner.LaunchOutcome
        do {
            result = try launcher(invocation)
        } catch let error as HarnWorkflowPreviewRunnerError {
            // Re-map preview-runner-shaped failures so callers see a
            // consistent error type.
            switch error {
            case .processLaunchFailed(let message):
                throw HarnWorkflowPatchRunnerError.processLaunchFailed(message)
            case .commandTimedOut(let command):
                throw HarnWorkflowPatchRunnerError.commandTimedOut(command)
            default:
                throw error
            }
        }

        let stdout = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if stdout.isEmpty {
            throw HarnWorkflowPatchRunnerError.commandFailed(
                exitCode: result.exitCode,
                stderr: result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }

        do {
            return try HarnJsonEnvelopeDecoder.decode(
                HarnWorkflowPatchValidationReport.self,
                from: stdout
            )
        } catch {
            throw HarnWorkflowPatchRunnerError.invalidReportJSON(error.localizedDescription)
        }
    }

    private func resolvePath(_ path: String, relativeTo projectRoot: String) -> String {
        if path.hasPrefix("/") {
            return (path as NSString).standardizingPath
        }
        return URL(fileURLWithPath: projectRoot, isDirectory: true)
            .appendingPathComponent(path)
            .standardizedFileURL
            .path
    }
}

/// Result of `harn workflow patch apply`. The output bundle path is
/// nil when Harn refused to apply (the report's `valid` is false).
public struct HarnWorkflowPatchApplyResult: Sendable, Equatable {
    public let report: HarnWorkflowPatchValidationReport
    public let outputBundlePath: String?

    public init(report: HarnWorkflowPatchValidationReport, outputBundlePath: String?) {
        self.report = report
        self.outputBundlePath = outputBundlePath
    }
}
