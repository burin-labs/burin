import Foundation

public enum HarnRunSessionViewLoaderError: LocalizedError, Equatable {
    case harnBinaryNotFound
    case commandFailed(arguments: [String], exitCode: Int32, output: String)
    case invalidOutput(String)

    public var errorDescription: String? {
        switch self {
        case .harnBinaryNotFound:
            return "Harn binary not found."
        case .commandFailed(let arguments, let exitCode, let output):
            return "harn \(arguments.joined(separator: " ")) failed with exit code \(exitCode): \(output)"
        case .invalidOutput(let message):
            return "Invalid Harn view output: \(message)"
        }
    }
}

public struct HarnRunSessionViewProcessResult: Equatable, Sendable {
    public let stdout: String
    public let stderr: String
    public let exitCode: Int32

    public init(stdout: String, stderr: String, exitCode: Int32) {
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
    }
}

public final class HarnRunSessionViewLoader: @unchecked Sendable {
    public typealias BinaryResolver = @Sendable (HarnVMConfig) -> String?
    public typealias CommandRunner = @Sendable (
        _ binaryPath: String,
        _ arguments: [String],
        _ projectRoot: String,
        _ environment: [String: String],
        _ timeoutSeconds: TimeInterval
    ) -> HarnRunSessionViewProcessResult

    private let config: HarnVMConfig
    private let binaryResolver: BinaryResolver
    private let commandRunner: CommandRunner

    public init(
        config: HarnVMConfig = HarnVMConfig(),
        binaryResolver: @escaping BinaryResolver = { HarnVMBridge.findHarnBinary(config: $0) },
        commandRunner: CommandRunner? = nil
    ) {
        self.config = config
        self.binaryResolver = binaryResolver
        self.commandRunner = commandRunner ?? Self.runProcess
    }

    public func runView(
        path: String,
        projectRoot: String,
        timeoutSeconds: TimeInterval = 30
    ) throws -> HarnRunView {
        let data = try runViewData(
            path: path,
            projectRoot: projectRoot,
            forceSession: false,
            timeoutSeconds: timeoutSeconds
        )
        return try decodeRunView(data)
    }

    public func runViewFromSessionAsync(
        sessionID: String, projectRoot: String, timeoutSeconds: TimeInterval = 30
    ) async throws -> HarnRunView {
        try await Task.detached(priority: .utility) {
            let data = try self.runViewData(
                path: sessionID, projectRoot: projectRoot, forceSession: false, fromSession: true, timeoutSeconds: timeoutSeconds
            )
            return try self.decodeRunView(data)
        }.value
    }

    private func decodeRunView(_ data: Data) throws -> HarnRunView {
        do {
            return try HarnRunView.decodeV1(data)
        } catch {
            throw HarnRunSessionViewLoaderError.invalidOutput(error.localizedDescription)
        }
    }

    public func sessionView(
        path: String,
        projectRoot: String,
        timeoutSeconds: TimeInterval = 30
    ) throws -> HarnSessionView {
        let data = try runViewData(
            path: path,
            projectRoot: projectRoot,
            forceSession: true,
            timeoutSeconds: timeoutSeconds
        )
        do {
            return try HarnSessionView.decodeV1(data)
        } catch {
            throw HarnRunSessionViewLoaderError.invalidOutput(error.localizedDescription)
        }
    }

    public func runViewAsync(
        path: String,
        projectRoot: String,
        timeoutSeconds: TimeInterval = 30
    ) async throws -> HarnRunView {
        try await Task.detached(priority: .utility) {
            try self.runView(path: path, projectRoot: projectRoot, timeoutSeconds: timeoutSeconds)
        }.value
    }

    public func sessionViewAsync(
        path: String,
        projectRoot: String,
        timeoutSeconds: TimeInterval = 30
    ) async throws -> HarnSessionView {
        try await Task.detached(priority: .utility) {
            try self.sessionView(path: path, projectRoot: projectRoot, timeoutSeconds: timeoutSeconds)
        }.value
    }

    private func runViewData(
        path: String,
        projectRoot: String,
        forceSession: Bool,
        fromSession: Bool = false,
        timeoutSeconds: TimeInterval
    ) throws -> Data {
        guard let binaryPath = binaryResolver(config) else {
            throw HarnRunSessionViewLoaderError.harnBinaryNotFound
        }
        var arguments = fromSession
            ? ["runs", "view", "--from-session", path, "--session-root", projectRoot, "--json"]
            : ["runs", "view", path, "--json"]
        if forceSession {
            arguments.insert("--session", at: 3)
        }
        let environment = HarnVMBridge.runtimeEnvironment(
            projectRoot: projectRoot,
            baseEnvironment: config.extraEnvironment
        )
        let result = commandRunner(binaryPath, arguments, projectRoot, environment, timeoutSeconds)
        guard result.exitCode == 0 else {
            let output = [result.stderr, result.stdout]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            throw HarnRunSessionViewLoaderError.commandFailed(
                arguments: arguments,
                exitCode: result.exitCode,
                output: output
            )
        }
        guard let data = result.stdout.data(using: .utf8) else {
            throw HarnRunSessionViewLoaderError.invalidOutput("stdout is not UTF-8")
        }
        return data
    }

    private static func runProcess(
        binaryPath: String,
        arguments: [String],
        projectRoot: String,
        environment: [String: String],
        timeoutSeconds: TimeInterval
    ) -> HarnRunSessionViewProcessResult {
        let result = HarnCLIProcess.run(
            binaryPath: binaryPath, arguments: arguments, projectRoot: projectRoot,
            environment: environment, timeoutSeconds: timeoutSeconds
        )
        return HarnRunSessionViewProcessResult(stdout: result.stdout, stderr: result.stderr, exitCode: result.exitCode)
    }
}
