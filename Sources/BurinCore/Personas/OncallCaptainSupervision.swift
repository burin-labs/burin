//
//  OncallCaptainSupervision.swift
//  BurinCore
//
//  Thin host plumbing for the Harn-owned oncall_captain supervision
//  projection. Swift loads project config, stages a JSON invocation,
//  launches the bundled `.harn` projection, decodes its `persona/update`
//  events, and appends them to the per-project NDJSON feed consumed by
//  `SupervisionFeed`.
//

import Foundation

public enum OncallCaptainSupervisionError: Error, LocalizedError, Equatable {
    case binaryNotFound
    case pipelineNotFound
    case invocationStagingFailed
    case harnInvocationFailed(exitCode: Int32, output: String)
    case invalidOutput(String)
    case decodeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            return "harn binary not found on PATH or under .cargo/bin."
        case .pipelineNotFound:
            return "bundled oncall_captain supervision pipeline not found."
        case .invocationStagingFailed:
            return "failed to stage oncall_captain supervision invocation."
        case .harnInvocationFailed(let exitCode, let output):
            return "oncall_captain supervision pipeline exited \(exitCode): \(output)"
        case .invalidOutput(let output):
            return "oncall_captain supervision pipeline returned invalid output: \(output)"
        case .decodeFailed(let detail):
            return "oncall_captain supervision events could not be decoded: \(detail)"
        }
    }
}

/// One run-scoped projection of a `PRMonitorWorkflowReport` into a
/// `SupervisionEvent` sequence. The projection rules live in Harn; this
/// type keeps the Swift call sites strongly typed.
public struct OncallCaptainSupervision: Sendable {
    public typealias Runner = @Sendable (
        _ report: PRMonitorWorkflowReport,
        _ config: OncallCaptainConfig,
        _ projectRoot: String?,
        _ baseEventID: Int64
    ) throws -> [SupervisionEvent]

    public let config: OncallCaptainConfig
    public let projectRoot: String?
    public let baseEventID: Int64

    private let runner: Runner

    public init(
        config: OncallCaptainConfig,
        projectRoot: String?,
        baseEventID: Int64 = 0,
        runner: Runner? = nil
    ) {
        self.config = config
        self.projectRoot = projectRoot
        self.baseEventID = baseEventID
        self.runner = runner ?? { report, config, projectRoot, baseEventID in
            try OncallCaptainSupervisionHarnRunner.run(
                report: report,
                config: config,
                projectRoot: projectRoot,
                baseEventID: baseEventID
            )
        }
    }

    public func events(from report: PRMonitorWorkflowReport) throws -> [SupervisionEvent] {
        try runner(report, config, projectRoot, baseEventID)
    }

    /// Convenience for transports that tail an on-disk NDJSON file.
    public func ndjson(from report: PRMonitorWorkflowReport) throws -> Data {
        try OncallCaptainSupervisionSink.ndjsonData(from: events(from: report))
    }
}

/// Appends projected supervision events to a per-project NDJSON file
/// at `<projectRoot>/.burin/personas/oncall_captain/events.ndjson`.
public enum OncallCaptainSupervisionSink {
    public static let relativeEventsPath = ".burin/personas/oncall_captain/events.ndjson"

    public static func eventsURL(projectRoot: String) -> URL {
        URL(fileURLWithPath: projectRoot)
            .appendingPathComponent(relativeEventsPath)
    }

    /// Append the projection of `report` to the project-level events
    /// file, allocating IDs after whatever is already on disk. Creates
    /// the parent directory as needed. Returns the events that were
    /// actually written so callers can also publish them directly into
    /// an in-memory bridge.
    @discardableResult
    public static func append(
        report: PRMonitorWorkflowReport,
        projectRoot: String,
        config: OncallCaptainConfig? = nil,
        fileManager: FileManager = .default
    ) throws -> [SupervisionEvent] {
        let url = eventsURL(projectRoot: projectRoot)
        try fileManager.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let resolvedConfig = config
            ?? OncallCaptainConfigLoader.load(projectRoot: projectRoot, fileManager: fileManager)
        let baseEventID = highestEventID(in: url, fileManager: fileManager)
        let projection = OncallCaptainSupervision(
            config: resolvedConfig,
            projectRoot: projectRoot,
            baseEventID: baseEventID
        )
        let events = try projection.events(from: report)
        guard !events.isEmpty else { return [] }
        let data = try ndjsonData(from: events)
        if fileManager.fileExists(atPath: url.path) {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } else {
            try data.write(to: url, options: .atomic)
        }
        return events
    }

    static func ndjsonData(from events: [SupervisionEvent]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var buffer = Data()
        for event in events {
            buffer.append(try encoder.encode(event))
            buffer.append(0x0A)
        }
        return buffer
    }

    private static func highestEventID(in url: URL, fileManager: FileManager) -> Int64 {
        guard fileManager.fileExists(atPath: url.path),
              let raw = try? String(contentsOf: url, encoding: .utf8) else {
            return 0
        }
        var maxID: Int64 = 0
        let decoder = JSONDecoder()
        for line in raw.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let data = Data(trimmed.utf8)
            if let event = try? decoder.decode(SupervisionEvent.self, from: data) {
                maxID = max(maxID, event.eventId)
            }
        }
        return maxID
    }
}

private enum OncallCaptainSupervisionHarnRunner {
    private static let pipelineName = "oncall-captain-supervision"
    private static let resultPrefix = "BURIN_ONCALL_SUPERVISION_RESULT:"

    static func run(
        report: PRMonitorWorkflowReport,
        config: OncallCaptainConfig,
        projectRoot: String?,
        baseEventID: Int64
    ) throws -> [SupervisionEvent] {
        let effectiveRoot = effectiveProjectRoot(projectRoot: projectRoot, report: report)
        let timeout: TimeInterval = 20
        let vmConfig = HarnVMConfig(
            timeoutSeconds: timeout,
            extraEnvironment: HarnVMBridge.runtimeEnvironment(projectRoot: effectiveRoot)
        )
        guard let binaryPath = HarnVMBridge.findHarnBinary(config: vmConfig) else {
            throw OncallCaptainSupervisionError.binaryNotFound
        }
        guard let pipelineURL = HarnHostPipelineResources.url(named: pipelineName) else {
            throw OncallCaptainSupervisionError.pipelineNotFound
        }
        guard let inputData = encodedInput(
            report: report,
            config: config,
            projectRoot: projectRoot,
            baseEventID: baseEventID
        ),
            let files = HarnIPCInvocationStaging.writeBundledInvocation(
                projectRoot: effectiveRoot,
                directoryPrefix: "oncall-captain-supervision",
                pipelineURL: pipelineURL,
                inputData: inputData
            ) else {
            throw OncallCaptainSupervisionError.invocationStagingFailed
        }
        defer { files.cleanup() }

        let result = try invokeHarn(
            binaryPath: binaryPath,
            files: files,
            effectiveRoot: effectiveRoot,
            environment: vmConfig.extraEnvironment,
            timeout: timeout
        )
        try validate(result)
        return try decodeEvents(from: result.stdout)
    }

    private static func effectiveProjectRoot(
        projectRoot: String?,
        report: PRMonitorWorkflowReport
    ) -> String {
        if let projectRoot, !projectRoot.isEmpty {
            return projectRoot
        }
        return report.bundle.projectRoot
    }

    private static func encodedInput(
        report: PRMonitorWorkflowReport,
        config: OncallCaptainConfig,
        projectRoot: String?,
        baseEventID: Int64
    ) -> Data? {
        let input = InvocationInput(
            config: InvocationConfig(config),
            projectRoot: projectRoot ?? "",
            baseEventID: baseEventID,
            report: report
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(input)
    }

    private static func invokeHarn(
        binaryPath: String,
        files: HarnIPCInvocationFiles,
        effectiveRoot: String,
        environment extraEnvironment: [String: String],
        timeout: TimeInterval
    ) throws -> SubprocessDrainResult {
        let currentDirectory = effectiveRoot.isEmpty ? FileManager.default.currentDirectoryPath : effectiveRoot
        var environment = try HarnVMBridge.harnModelProcessEnvironment(extra: extraEnvironment)
        environment["PWD"] = currentDirectory
        let arguments = files.runArguments()
        do {
            return try SubprocessDrain.run(
                executable: binaryPath,
                arguments: arguments,
                currentDirectory: currentDirectory,
                environment: environment,
                timeout: timeout,
                drainQueueLabel: "burin.oncall-captain-supervision.drain"
            )
        } catch SubprocessDrainError.timedOut(_, let command) {
            throw OncallCaptainSupervisionError.harnInvocationFailed(
                exitCode: -1,
                output: "Timed out running \(command)"
            )
        } catch {
            throw OncallCaptainSupervisionError.harnInvocationFailed(
                exitCode: -1,
                output: String(describing: error)
            )
        }
    }

    private static func validate(_ result: SubprocessDrainResult) throws {
        guard result.exitCode == 0 else {
            let combined = [result.stdout, result.stderr]
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw OncallCaptainSupervisionError.harnInvocationFailed(
                exitCode: result.exitCode,
                output: combined
            )
        }
    }

    private static func decodeEvents(from stdout: String) throws -> [SupervisionEvent] {
        guard let json = extractResultText(from: stdout),
              let data = json.data(using: .utf8) else {
            throw OncallCaptainSupervisionError.invalidOutput(stdout)
        }
        do {
            return try JSONDecoder().decode([SupervisionEvent].self, from: data)
        } catch {
            throw OncallCaptainSupervisionError.decodeFailed(error.localizedDescription)
        }
    }

    private static func extractResultText(from stdout: String) -> String? {
        stdout.components(separatedBy: .newlines)
            .last { $0.hasPrefix(resultPrefix) }
            .map { String($0.dropFirst(resultPrefix.count)) }
    }
}

private struct InvocationInput: Encodable {
    let config: InvocationConfig
    let projectRoot: String
    let baseEventID: Int64
    let report: PRMonitorWorkflowReport

    private enum CodingKeys: String, SnakeCaseCodingKey { case config, projectRoot, baseEventID, report }
}

private struct InvocationConfig: Encodable {
    let personaInstanceID: String?
    let personaVersion: String
    let displayName: String?
    let escalationTarget: String
    let allowedSideEffects: [String]

    init(_ config: OncallCaptainConfig) {
        self.personaInstanceID = config.personaInstanceID
        self.personaVersion = config.personaVersion
        self.displayName = config.displayName
        self.escalationTarget = config.escalationTarget
        self.allowedSideEffects = config.allowedSideEffects
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case personaInstanceID, personaVersion, displayName, escalationTarget, allowedSideEffects
    }
}
