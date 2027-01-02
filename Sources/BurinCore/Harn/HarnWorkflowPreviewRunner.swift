import Foundation

public enum HarnWorkflowPreviewRunnerError: Error, Equatable, LocalizedError {
    case harnBinaryNotFound
    case bundleNotFound(String)
    case processLaunchFailed(String)
    case commandTimedOut(String)
    case commandFailed(exitCode: Int32, stderr: String)
    case invalidPreviewJSON(String)

    public var errorDescription: String? {
        switch self {
        case .harnBinaryNotFound:
            return "Could not locate the harn binary. Run ./scripts/fetch-harn.sh or set BURIN_HARN_BINARY."
        case let .bundleNotFound(path):
            return "Workflow bundle not found: \(path)"
        case let .processLaunchFailed(message):
            return "Failed to launch harn workflow preview: \(message)"
        case let .commandTimedOut(command):
            return "Timed out running \(command)"
        case let .commandFailed(exitCode, stderr):
            return stderr.isEmpty
                ? "harn workflow preview exited \(exitCode)"
                : "harn workflow preview exited \(exitCode): \(stderr)"
        case let .invalidPreviewJSON(message):
            return "Failed to parse harn workflow preview JSON: \(message)"
        }
    }
}

public final class HarnWorkflowPreviewRunner: Sendable {
    public struct LaunchInvocation: Sendable, Equatable {
        public let executable: String
        public let arguments: [String]
        public let currentDirectory: String
        public let timeout: TimeInterval
    }

    public struct LaunchOutcome: Sendable, Equatable {
        public var exitCode: Int32
        public var stdout: String
        public var stderr: String

        public init(exitCode: Int32, stdout: String, stderr: String) {
            self.exitCode = exitCode
            self.stdout = stdout
            self.stderr = stderr
        }
    }

    public typealias Launcher = @Sendable (LaunchInvocation) throws -> LaunchOutcome

    private let requireTrust: @Sendable (String) throws -> Void
    private let launcher: Launcher

    public init(
        requireTrust: @escaping @Sendable (String) throws -> Void = WorkspaceTrustStore.shared.requireProjectPrograms(in:),
        launcher: Launcher? = nil
    ) {
        self.requireTrust = requireTrust
        self.launcher = launcher ?? Self.defaultLauncher
    }

    public func previewBundle(
        at bundlePath: String,
        projectRoot: String,
        config: HarnVMConfig = HarnVMConfig(),
        timeout: TimeInterval = 10
    ) throws -> HarnWorkflowPreview {
        try requireTrust(projectRoot)
        guard let binaryPath = HarnVMBridge.findHarnBinary(config: config) else {
            throw HarnWorkflowPreviewRunnerError.harnBinaryNotFound
        }

        let resolvedBundlePath = resolvePath(bundlePath, relativeTo: projectRoot)
        guard FileManager.default.fileExists(atPath: resolvedBundlePath) else {
            throw HarnWorkflowPreviewRunnerError.bundleNotFound(bundlePath)
        }

        let invocation = LaunchInvocation(
            executable: binaryPath,
            arguments: ["workflow", "preview", "--bundle", resolvedBundlePath, "--json"],
            currentDirectory: projectRoot,
            timeout: timeout
        )
        let result = try launcher(invocation)

        let stdout = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.exitCode != 0, stdout.isEmpty {
            throw HarnWorkflowPreviewRunnerError.commandFailed(
                exitCode: result.exitCode,
                stderr: result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }

        do {
            return try HarnJsonEnvelopeDecoder.decode(HarnWorkflowPreview.self, from: stdout)
        } catch {
            throw HarnWorkflowPreviewRunnerError.invalidPreviewJSON(error.localizedDescription)
        }
    }

    private func resolvePath(_ path: String, relativeTo projectRoot: String) -> String {
        if path.hasPrefix("/") {
            return path
        }
        return URL(fileURLWithPath: projectRoot, isDirectory: true)
            .appendingPathComponent(path)
            .standardizedFileURL
            .path
    }

    static let defaultLauncher: Launcher = { invocation in
        do {
            let result = try SubprocessDrain.run(
                executable: invocation.executable,
                arguments: invocation.arguments,
                currentDirectory: invocation.currentDirectory,
                environment: ProcessInfo.processInfo.environment,
                timeout: invocation.timeout,
                drainQueueLabel: "burin.harn.preview.drain"
            )
            return LaunchOutcome(
                exitCode: result.exitCode,
                stdout: result.stdout,
                stderr: result.stderr
            )
        } catch SubprocessDrainError.launchFailed(let message) {
            throw HarnWorkflowPreviewRunnerError.processLaunchFailed(message)
        } catch SubprocessDrainError.timedOut(_, let command) {
            throw HarnWorkflowPreviewRunnerError.commandTimedOut(command)
        }
    }
}
