//
//  NativeHistoryRetention.swift
//  BurinApp
//
//  Native projection of the Rust-owned local history-retention contract.
//

import BurinCore
import Foundation

private protocol NativeHistoryRetentionResponse: Decodable {
    func validate(for projectRoot: String) throws
}

struct NativeHistoryRetentionStatus: NativeHistoryRetentionResponse, Equatable, Sendable {
    let retentionDays: Int
    let enabled: Bool
    let summary: String
    let lastReceipt: NativeHistoryRetentionReceipt?

    func validate(for projectRoot: String) throws {
        try lastReceipt?.validateIdentity(for: projectRoot)
    }
}

struct NativeHistoryRetentionReceipt: NativeHistoryRetentionResponse, Equatable, Sendable {
    enum Outcome: String, Decodable, Equatable, Sendable {
        case swept
        case nothingToDo = "nothing_to_do"
        case disabled
        case cleared
        case blocked
    }

    let schemaVersion: Int
    let outcome: Outcome
    let projectRoot: String
    let retentionDays: Int
    let summary: String
    let errors: [String]

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case schemaVersion, outcome, projectRoot, retentionDays, summary, errors
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        outcome = try container.decode(Outcome.self, forKey: .outcome)
        projectRoot = try container.decode(String.self, forKey: .projectRoot)
        retentionDays = try container.decode(Int.self, forKey: .retentionDays)
        summary = try container.decode(String.self, forKey: .summary)
        errors = try container.decodeIfPresent([String].self, forKey: .errors) ?? []
    }

    init(
        schemaVersion: Int,
        outcome: Outcome,
        projectRoot: String,
        retentionDays: Int,
        summary: String,
        errors: [String]
    ) {
        self.schemaVersion = schemaVersion
        self.outcome = outcome
        self.projectRoot = projectRoot
        self.retentionDays = retentionDays
        self.summary = summary
        self.errors = errors
    }

    func validate(for projectRoot: String) throws {
        try validateIdentity(for: projectRoot)
        guard errors.isEmpty else {
            throw NativeHistoryRetentionError.partialFailure(errors)
        }
    }

    fileprivate func validateIdentity(for expectedProjectRoot: String) throws {
        guard schemaVersion == 1 else {
            throw NativeHistoryRetentionError.unsupportedSchema(schemaVersion)
        }
        guard Self.normalized(projectRoot) == Self.normalized(expectedProjectRoot) else {
            throw NativeHistoryRetentionError.unexpectedProjectRoot
        }
    }

    private static func normalized(_ path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
    }
}

enum NativeHistoryRetentionError: LocalizedError, Equatable {
    case binaryUnavailable
    case commandFailed(exitCode: Int32, message: String)
    case invalidResponse
    case unsupportedSchema(Int)
    case unexpectedProjectRoot
    case partialFailure([String])
    case operationSuperseded
    /// A reply, here or in another process, kept the project to itself.
    case historyInUse

    /// Harn names the reason in its error, and only there.
    fileprivate var isProjectInUse: Bool {
        guard case let .partialFailure(errors) = self else { return false }
        return errors.contains { $0.contains("project_lease_held") }
    }

    var errorDescription: String? {
        switch self {
        case .binaryUnavailable:
            return SettingsL10n.Privacy.helperUnavailable
        case let .commandFailed(_, message):
            return message.isEmpty ? SettingsL10n.Privacy.operationFailed : message
        case .invalidResponse:
            return SettingsL10n.Privacy.invalidResponse
        case let .unsupportedSchema(version):
            return SettingsL10n.Privacy.unsupportedReceiptVersion(version)
        case .unexpectedProjectRoot:
            return SettingsL10n.Privacy.unexpectedProject
        case let .partialFailure(errors):
            return errors.joined(separator: "\n")
        case .operationSuperseded:
            return SettingsL10n.Privacy.operationSuperseded
        case .historyInUse:
            return SettingsL10n.Privacy.historyInUse
        }
    }
}

enum NativeHistoryRetention {
    typealias BinaryResolver = @Sendable () -> String?
    typealias CommandRunner = @Sendable (
        _ binaryPath: String,
        _ arguments: [String],
        _ projectRoot: String,
        _ environment: [String: String],
        _ timeoutSeconds: TimeInterval
    ) async -> BoundedCLIProcessResult

    static let binaryOverrideEnvironmentKey = HarnVMBridge.burinRuntimeOverrideEnv
    static let bundledBinaryName = HarnVMBridge.burinRuntimeBinaryName

    static func status(
        projectRoot: String,
        binaryResolver: BinaryResolver = resolveBinary,
        commandRunner: CommandRunner = runCommand
    ) async throws -> NativeHistoryRetentionStatus {
        try await execute(
            projectRoot: projectRoot,
            arguments: ["sessions", "retention"],
            timeoutSeconds: 15,
            binaryResolver: binaryResolver,
            commandRunner: commandRunner
        )
    }

    static func setRetentionDays(
        _ days: Int,
        projectRoot: String,
        binaryResolver: BinaryResolver = resolveBinary,
        commandRunner: CommandRunner = runCommand
    ) async throws -> NativeHistoryRetentionStatus {
        try await execute(
            projectRoot: projectRoot,
            arguments: ["sessions", "retention", String(days)],
            timeoutSeconds: 15,
            binaryResolver: binaryResolver,
            commandRunner: commandRunner
        )
    }

    /// Ends the sweep when the calling task is cancelled.
    static func sweep(
        projectRoot: String,
        keep: [String] = [],
        binaryResolver: BinaryResolver = resolveBinary,
        commandRunner: CommandRunner = runCancellableCommand
    ) async throws -> NativeHistoryRetentionReceipt {
        try await execute(
            projectRoot: projectRoot,
            arguments: ["sessions", "sweep"] + keep.map { "--keep=\($0)" },
            timeoutSeconds: 120,
            binaryResolver: binaryResolver,
            commandRunner: commandRunner
        )
    }

    /// Delete a project's history once these stopped turns have ended, which may
    /// write until then, and the project is free. Harn refuses while a turn holds it.
    @MainActor
    static func clear(
        projectRoot: String,
        afterTurns turns: [Task<Void, Never>],
        patience: Duration = .seconds(8),
        binaryResolver: BinaryResolver = resolveBinary,
        commandRunner: CommandRunner = runCommand
    ) async throws -> NativeHistoryRetentionReceipt {
        let deadline = ContinuousClock.now + patience
        var running = turns.count
        for turn in turns {
            Task { @MainActor in
                await turn.value
                running -= 1
            }
        }
        while true {
            if running == 0 {
                do {
                    return try await clear(
                        projectRoot: projectRoot,
                        binaryResolver: binaryResolver,
                        commandRunner: commandRunner
                    )
                } catch let error as NativeHistoryRetentionError where error.isProjectInUse {}
            }
            guard ContinuousClock.now < deadline else { throw NativeHistoryRetentionError.historyInUse }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    static func clear(
        projectRoot: String,
        binaryResolver: BinaryResolver = resolveBinary,
        commandRunner: CommandRunner = runCommand
    ) async throws -> NativeHistoryRetentionReceipt {
        try await execute(
            projectRoot: projectRoot,
            arguments: ["sessions", "clear", "--yes"],
            timeoutSeconds: 120,
            binaryResolver: binaryResolver,
            commandRunner: commandRunner
        )
    }

    static func resolveBinary() -> String? {
        HarnVMBridge.findBurinRuntimeBinary()
    }

    private static func execute<Response: NativeHistoryRetentionResponse>(
        projectRoot: String,
        arguments: [String],
        timeoutSeconds: TimeInterval,
        binaryResolver: BinaryResolver,
        commandRunner: CommandRunner
    ) async throws -> Response {
        guard let binaryPath = binaryResolver() else {
            throw NativeHistoryRetentionError.binaryUnavailable
        }
        let result = await commandRunner(
            binaryPath,
            ["headless", "--project", projectRoot, "--print-json"] + arguments,
            projectRoot,
            ProcessInfo.processInfo.environment,
            timeoutSeconds
        )
        guard result.exitCode == 0 else {
            throw NativeHistoryRetentionError.commandFailed(
                exitCode: result.exitCode,
                message: result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        guard let data = result.output.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(Response.self, from: data) else {
            throw NativeHistoryRetentionError.invalidResponse
        }
        try decoded.validate(for: projectRoot)
        return decoded
    }

    private static func runCommand(
        binaryPath: String,
        arguments: [String],
        projectRoot: String,
        environment: [String: String],
        timeoutSeconds: TimeInterval
    ) async -> BoundedCLIProcessResult {
        await BoundedCLIProcessRunner.run(
            binaryPath: binaryPath,
            arguments: arguments,
            projectRoot: projectRoot,
            environment: environment,
            timeoutSeconds: timeoutSeconds
        )
    }

    private static func runCancellableCommand(
        binaryPath: String,
        arguments: [String],
        projectRoot: String,
        environment: [String: String],
        timeoutSeconds: TimeInterval
    ) async -> BoundedCLIProcessResult {
        await BoundedCLIProcessRunner.run(
            binaryPath: binaryPath,
            arguments: arguments,
            projectRoot: projectRoot,
            environment: environment,
            timeoutSeconds: timeoutSeconds,
            endsWhenCancelled: true
        )
    }
}
