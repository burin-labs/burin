import Foundation

public enum HarnSessionBundleExportMode: String, CaseIterable, Sendable {
    case sanitized
    case local
    case replayOnly = "replay_only"

    public var cliFlag: String? {
        switch self {
        case .sanitized:
            return nil
        case .local:
            return "--local"
        case .replayOnly:
            return "--replay-only"
        }
    }
}

public struct HarnSessionBundleRedactionEntry: Decodable, Equatable, Sendable {
    public let path: String
    public let redactionClass: String
    public let action: String
    public let replacement: String?

    enum CodingKeys: String, CodingKey {
        case path
        case redactionClass = "class"
        case action
        case replacement
    }
}

public struct HarnSessionBundleSummary: Equatable, Sendable {
    public let bundleID: String
    public let schemaVersion: Int
    public let mode: String
    public let runRecordID: String
    public let sourceStatus: String
    public let redactionEntries: [HarnSessionBundleRedactionEntry]
    public let replayHasRunRecord: Bool
    public let attachmentCount: Int

    public var redactionEntryCount: Int {
        redactionEntries.count
    }
}

public struct HarnSessionBundleOperationResult: Equatable, Sendable {
    public let outputPath: String?
    public let summary: HarnSessionBundleSummary?
    public let stdout: String
    public let stderr: String
}

public enum HarnSessionBundleServiceError: LocalizedError, Equatable {
    case harnBinaryNotFound
    case commandFailed(arguments: [String], exitCode: Int32, output: String)
    case missingOutputPath(String)
    case invalidBundle(String)

    public var errorDescription: String? {
        switch self {
        case .harnBinaryNotFound:
            return "Harn binary not found."
        case .commandFailed(let arguments, let exitCode, let output):
            return "harn \(arguments.joined(separator: " ")) failed with exit code \(exitCode): \(output)"
        case .missingOutputPath(let command):
            return "Harn \(command) did not report an output path."
        case .invalidBundle(let reason):
            return "Invalid Harn session bundle: \(reason)"
        }
    }
}

public struct HarnSessionBundleProcessResult: Equatable, Sendable {
    public let stdout: String
    public let stderr: String
    public let exitCode: Int32

    public init(stdout: String, stderr: String, exitCode: Int32) {
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
    }
}

public final class HarnSessionBundleService: @unchecked Sendable {
    public typealias BinaryResolver = @Sendable (HarnVMConfig) -> String?
    public typealias CommandRunner = @Sendable (
        _ binaryPath: String,
        _ arguments: [String],
        _ projectRoot: String,
        _ environment: [String: String],
        _ timeoutSeconds: TimeInterval
    ) async -> HarnSessionBundleProcessResult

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
        self.commandRunner = commandRunner ?? Self.defaultCommandRunner
    }

    public func exportBundle(
        runRecordPath: String,
        outputPath: String?,
        projectRoot: String,
        mode: HarnSessionBundleExportMode = .sanitized,
        includeAttachments: Bool = false,
        timeoutSeconds: TimeInterval = 30
    ) async throws -> HarnSessionBundleOperationResult {
        let writingBundle = outputPath?.nilIfBlank != nil
        if let preview = try Self.previewExistingSessionBundle(
            path: runRecordPath,
            projectRoot: projectRoot,
            writingBundle: writingBundle
        ) {
            return preview
        }
        let sanitizerInput = try Self.runRecordPathForSanitizer(
            path: runRecordPath,
            projectRoot: projectRoot
        )
        var arguments = ["session", "export", sanitizerInput]
        let requestedOutputPath = outputPath?.nilIfBlank
        if let flag = mode.cliFlag {
            arguments.append(flag)
        }
        if includeAttachments {
            arguments.append("--include-attachments")
        }
        if let requestedOutputPath {
            arguments += ["--out", requestedOutputPath]
        }

        let processResult = try await run(arguments: arguments, projectRoot: projectRoot, timeoutSeconds: timeoutSeconds)
        let resolvedRequestedOutputPath = requestedOutputPath.map {
            Self.absolutePath($0, projectRoot: projectRoot)
        }
        let renderedBundle: String
        if let resolvedRequestedOutputPath {
            renderedBundle = try String(contentsOfFile: resolvedRequestedOutputPath, encoding: .utf8)
        } else {
            renderedBundle = processResult.stdout
        }
        let printedOutputPath = normalizedPrintedPath(processResult.stdout).map {
            Self.absolutePath($0, projectRoot: projectRoot)
        }
        return HarnSessionBundleOperationResult(
            outputPath: printedOutputPath ?? resolvedRequestedOutputPath,
            summary: try Self.parseBundleSummary(renderedBundle),
            stdout: processResult.stdout,
            stderr: processResult.stderr
        )
    }

    public func redactionPreview(
        runRecordPath: String,
        projectRoot: String,
        timeoutSeconds: TimeInterval = 30
    ) async throws -> HarnSessionBundleOperationResult {
        try await exportBundle(
            runRecordPath: runRecordPath,
            outputPath: nil,
            projectRoot: projectRoot,
            mode: .sanitized,
            includeAttachments: false,
            timeoutSeconds: timeoutSeconds
        )
    }

    public func importBundle(
        bundlePath: String,
        outputPath: String?,
        projectRoot: String,
        allowUnsafeSecretMarkers: Bool = false,
        timeoutSeconds: TimeInterval = 30
    ) async throws -> HarnSessionBundleOperationResult {
        var arguments = ["session", "import", bundlePath]
        let requestedOutputPath = outputPath?.nilIfBlank
        if let requestedOutputPath {
            arguments += ["--out", requestedOutputPath]
        }
        if allowUnsafeSecretMarkers {
            arguments.append("--allow-unsafe-secret-markers")
        }

        let processResult = try await run(arguments: arguments, projectRoot: projectRoot, timeoutSeconds: timeoutSeconds)
        let printedPath = normalizedPrintedPath(processResult.stdout) ?? requestedOutputPath
        guard let importedPath = printedPath, !importedPath.isEmpty else {
            throw HarnSessionBundleServiceError.missingOutputPath("session import")
        }
        return HarnSessionBundleOperationResult(
            outputPath: Self.absolutePath(importedPath, projectRoot: projectRoot),
            summary: try? Self.parseBundleSummary(
                String(
                    contentsOfFile: Self.absolutePath(bundlePath, projectRoot: projectRoot),
                    encoding: .utf8
                )
            ),
            stdout: processResult.stdout,
            stderr: processResult.stderr
        )
    }

    public func validateBundle(
        bundlePath: String,
        projectRoot: String,
        allowUnsafeSecretMarkers: Bool = false,
        timeoutSeconds: TimeInterval = 30
    ) async throws -> HarnSessionBundleOperationResult {
        var arguments = ["session", "validate", bundlePath, "--json"]
        if allowUnsafeSecretMarkers {
            arguments.append("--allow-unsafe-secret-markers")
        }
        let processResult = try await run(arguments: arguments, projectRoot: projectRoot, timeoutSeconds: timeoutSeconds)
        return HarnSessionBundleOperationResult(
            outputPath: nil,
            summary: try? Self.parseBundleSummary(
                String(
                    contentsOfFile: Self.absolutePath(bundlePath, projectRoot: projectRoot),
                    encoding: .utf8
                )
            ),
            stdout: processResult.stdout,
            stderr: processResult.stderr
        )
    }

    public static func parseBundleSummary(_ content: String) throws -> HarnSessionBundleSummary {
        guard let data = content.data(using: .utf8) else {
            throw HarnSessionBundleServiceError.invalidBundle("content is not UTF-8")
        }
        do {
            let bundle = try JSONDecoder().decode(BundleEnvelope.self, from: data)
            return HarnSessionBundleSummary(
                bundleID: bundle.bundleID,
                schemaVersion: bundle.schemaVersion,
                mode: bundle.redaction.mode,
                runRecordID: bundle.source.runRecordID,
                sourceStatus: bundle.source.status,
                redactionEntries: bundle.redaction.entries,
                replayHasRunRecord: bundle.replay.runRecord != nil,
                attachmentCount: bundle.attachments.count
            )
        } catch {
            throw HarnSessionBundleServiceError.invalidBundle(error.localizedDescription)
        }
    }

    private func run(
        arguments: [String],
        projectRoot: String,
        timeoutSeconds: TimeInterval
    ) async throws -> HarnSessionBundleProcessResult {
        guard let binaryPath = binaryResolver(config) else {
            throw HarnSessionBundleServiceError.harnBinaryNotFound
        }
        let environment = HarnVMBridge.runtimeEnvironment(
            projectRoot: projectRoot,
            baseEnvironment: config.extraEnvironment
        )
        let result = await commandRunner(binaryPath, arguments, projectRoot, environment, timeoutSeconds)
        guard result.exitCode == 0 else {
            let output = [result.stderr, result.stdout]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            throw HarnSessionBundleServiceError.commandFailed(
                arguments: arguments,
                exitCode: result.exitCode,
                output: output
            )
        }
        return result
    }

    private static let defaultCommandRunner: CommandRunner = { binaryPath, arguments, projectRoot, environment, timeoutSeconds in
        await Task.detached(priority: .utility) {
            runProcess(
                binaryPath: binaryPath,
                arguments: arguments,
                projectRoot: projectRoot,
                environment: environment,
                timeoutSeconds: timeoutSeconds
            )
        }.value
    }

    private static func runProcess(
        binaryPath: String,
        arguments: [String],
        projectRoot: String,
        environment: [String: String],
        timeoutSeconds: TimeInterval
    ) -> HarnSessionBundleProcessResult {
        let result = HarnCLIProcess.run(
            binaryPath: binaryPath, arguments: arguments, projectRoot: projectRoot,
            environment: environment, timeoutSeconds: timeoutSeconds
        )
        return HarnSessionBundleProcessResult(stdout: result.stdout, stderr: result.stderr, exitCode: result.exitCode)
    }

    private static func previewExistingSessionBundle(
        path: String,
        projectRoot: String,
        writingBundle: Bool
    ) throws -> HarnSessionBundleOperationResult? {
        let resolved = absolutePath(path, projectRoot: projectRoot)
        guard FileManager.default.isReadableFile(atPath: resolved) else { return nil }
        let content = try String(contentsOfFile: resolved, encoding: .utf8)
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw HarnSessionBundleServiceError.invalidBundle("session document is empty")
        }
        guard let data = trimmed.data(using: .utf8) else {
            throw HarnSessionBundleServiceError.invalidBundle("session document is not valid JSON")
        }
        let object: [String: Any]
        do {
            guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw HarnSessionBundleServiceError.invalidBundle("session document is not valid JSON")
            }
            object = parsed
        } catch let error as HarnSessionBundleServiceError {
            throw error
        } catch {
            throw HarnSessionBundleServiceError.invalidBundle("session document is not valid JSON")
        }
        switch object["_type"] as? String {
        case "harn_session_bundle":
            if writingBundle {
                throw HarnSessionBundleServiceError.invalidBundle(
                    "sessions export requires a run-record, not a session bundle"
                )
            }
            let mode = ((object["redaction"] as? [String: Any])?["mode"] as? String) ?? ""
            if mode == "sanitized" || mode == "replay_only" || mode == "replay-only" {
                return HarnSessionBundleOperationResult(
                    outputPath: nil,
                    summary: try parseBundleSummary(trimmed),
                    stdout: trimmed,
                    stderr: ""
                )
            }
            return nil
        case "run_record", .none:
            return nil
        case .some(let other):
            throw HarnSessionBundleServiceError.invalidBundle(
                "unsupported session document type \(other)"
            )
        }
    }

    private static func runRecordPathForSanitizer(path: String, projectRoot: String) throws -> String {
        let resolved = absolutePath(path, projectRoot: projectRoot)
        guard FileManager.default.isReadableFile(atPath: resolved),
              let content = try? String(contentsOfFile: resolved, encoding: .utf8),
              let data = content.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["_type"] as? String == "harn_session_bundle"
        else {
            return path
        }
        guard let replay = object["replay"] as? [String: Any],
              let runRecord = replay["run_record"]
        else {
            throw HarnSessionBundleServiceError.invalidBundle(
                "session bundle is missing replay.run_record"
            )
        }
        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-preview-run-\(UUID().uuidString).json")
        let stagedData = try JSONSerialization.data(withJSONObject: runRecord, options: [.prettyPrinted])
        try stagedData.write(to: staged, options: .atomic)
        return staged.path
    }

    private func normalizedPrintedPath(_ stdout: String) -> String? {
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("{") else { return nil }
        return trimmed.components(separatedBy: .newlines).last?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func absolutePath(_ path: String, projectRoot: String) -> String {
        if path.hasPrefix("/") {
            return path
        }
        return URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: projectRoot, isDirectory: true))
            .standardizedFileURL
            .path
    }
}

private extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : self
    }
}

private struct BundleEnvelope: Decodable {
    let schemaVersion: Int
    let bundleID: String
    let source: BundleSource
    let redaction: BundleRedaction
    let replay: BundleReplay
    let attachments: [BundleAttachment]

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schemaVersion, bundleID, source, redaction, replay, attachments
    }
}

private struct BundleSource: Decodable {
    let runRecordID: String
    let status: String

    enum CodingKeys: String, SnakeCaseCodingKey { case runRecordID, status }
}

private struct BundleRedaction: Decodable {
    let mode: String
    let entries: [HarnSessionBundleRedactionEntry]
}

private struct BundleReplay: Decodable {
    let runRecord: AnyDecodableValue?

    enum CodingKeys: String, SnakeCaseCodingKey { case runRecord }
}

private struct BundleAttachment: Decodable {}

private struct AnyDecodableValue: Decodable {}
