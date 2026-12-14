import Foundation
import LSPClient

public enum HarnGuardModelIntegrity: String, Sendable, Equatable {
    case ok
    case failed
    case unknown
    case notInstalled
}

public struct HarnGuardModelInfo: Identifiable, Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let licenseId: String
    public let detail: String?
    public let estimatedSizeBytes: Int64?
    public let isDefault: Bool
    public let isGated: Bool
    public let isInstalled: Bool
    public let integrity: HarnGuardModelIntegrity

    public init(
        id: String,
        displayName: String,
        licenseId: String,
        detail: String? = nil,
        estimatedSizeBytes: Int64? = nil,
        isDefault: Bool = false,
        isGated: Bool = false,
        isInstalled: Bool = false,
        integrity: HarnGuardModelIntegrity = .notInstalled
    ) {
        self.id = id
        self.displayName = displayName
        self.licenseId = licenseId
        self.detail = detail
        self.estimatedSizeBytes = estimatedSizeBytes
        self.isDefault = isDefault
        self.isGated = isGated
        self.isInstalled = isInstalled
        self.integrity = integrity
    }
}

public struct HarnGuardModelSnapshot: Sendable, Equatable {
    public let models: [HarnGuardModelInfo]
    public let binaryPath: String
    public let stateDirectory: String?
    public let catalogOutput: String
    public let statusOutput: String

    public init(
        models: [HarnGuardModelInfo],
        binaryPath: String,
        stateDirectory: String?,
        catalogOutput: String,
        statusOutput: String
    ) {
        self.models = models
        self.binaryPath = binaryPath
        self.stateDirectory = stateDirectory
        self.catalogOutput = catalogOutput
        self.statusOutput = statusOutput
    }
}

public struct HarnGuardCommandResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }

    public var output: String {
        [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    public var succeeded: Bool { exitCode == 0 }
}

public enum HarnGuardModelManagerError: LocalizedError, Sendable {
    case binaryNotFound
    case commandFailed(arguments: [String], result: HarnGuardCommandResult)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            return "Harn runtime not found. Install the bundled runtime or run scripts/fetch-harn.sh."
        case .commandFailed(let arguments, let result):
            let command = (["harn"] + arguments).joined(separator: " ")
            let detail = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.isEmpty {
                return "\(command) exited with status \(result.exitCode)."
            }
            return "\(command) exited with status \(result.exitCode): \(detail)"
        }
    }
}

public final class HarnGuardModelManager: @unchecked Sendable {
    public typealias BinaryResolver = @Sendable (HarnVMConfig) -> String?

    public static let recommendedModelID = "deberta-v3-prompt-injection-v2"

    private struct KnownModel {
        let displayName: String
        let licenseId: String
        let detail: String
        let estimatedSizeBytes: Int64?
        let isDefault: Bool
        let isGated: Bool
    }

    private static let knownModels: [String: KnownModel] = [
        "deberta-v3-prompt-injection-v2": KnownModel(
            displayName: "ProtectAI DeBERTa-v3 prompt-injection v2",
            licenseId: "Apache-2.0",
            detail: "Apache-2.0, ungated. Recommended default; no account or license gate.",
            estimatedSizeBytes: 747_213_088,
            isDefault: true,
            isGated: false
        ),
        "llama-prompt-guard-2-86m": KnownModel(
            displayName: "Meta Llama Prompt Guard 2 (86M, ONNX)",
            licenseId: "Llama-Community",
            detail: "Higher recall, gated by Hugging Face access and HF_TOKEN.",
            estimatedSizeBytes: nil,
            isDefault: false,
            isGated: true
        )
    ]

    private let binaryResolver: BinaryResolver

    public init(binaryResolver: @escaping BinaryResolver = { HarnVMBridge.findHarnBinary(config: $0) }) {
        self.binaryResolver = binaryResolver
    }

    public func snapshot(projectRoot: String?) async throws -> HarnGuardModelSnapshot {
        let environment = runtimeEnvironment(projectRoot: projectRoot)
        let config = HarnVMConfig(extraEnvironment: environment)
        guard let binaryPath = binaryResolver(config) else {
            throw HarnGuardModelManagerError.binaryNotFound
        }

        let catalog = try await run(
            binaryPath: binaryPath,
            arguments: ["guard", "list", "--catalog"],
            environment: environment
        )
        let status = try await run(
            binaryPath: binaryPath,
            arguments: ["guard", "status"],
            environment: environment
        )

        return HarnGuardModelSnapshot(
            models: Self.parseModels(catalogOutput: catalog.stdout, statusOutput: status.stdout),
            binaryPath: binaryPath,
            stateDirectory: stateDirectory(projectRoot: projectRoot),
            catalogOutput: catalog.stdout,
            statusOutput: status.stdout
        )
    }

    @discardableResult
    public func install(
        modelID: String = recommendedModelID,
        projectRoot: String?,
        force: Bool = false
    ) async throws -> HarnGuardCommandResult {
        var arguments = ["guard", "install", modelID, "--accept-license"]
        if force {
            arguments.append("--force")
        }
        return try await runGuard(arguments: arguments, projectRoot: projectRoot)
    }

    @discardableResult
    public func remove(
        modelID: String,
        projectRoot: String?
    ) async throws -> HarnGuardCommandResult {
        try await runGuard(arguments: ["guard", "remove", modelID], projectRoot: projectRoot)
    }

    @discardableResult
    public func verify(projectRoot: String?) async throws -> HarnGuardCommandResult {
        let result = try await runGuard(arguments: ["guard", "status"], projectRoot: projectRoot)
        if result.output.localizedCaseInsensitiveContains("integrity: FAILED") {
            throw HarnGuardModelManagerError.commandFailed(arguments: ["guard", "status"], result: result)
        }
        return result
    }

    public static func parseModels(catalogOutput: String, statusOutput: String) -> [HarnGuardModelInfo] {
        var modelsByID: [String: HarnGuardModelInfo] = [:]
        var currentModelID: String?

        for rawLine in catalogOutput.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            if rawLine.hasPrefix("  "), !rawLine.hasPrefix("    "), !line.hasPrefix("(") {
                let columns = splitCatalogColumns(line)
                guard let id = columns.first, !id.isEmpty else { continue }
                let known = knownModels[id]
                let license = columns.first(where: { $0.hasPrefix("[") && $0.hasSuffix("]") })?
                    .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                    ?? known?.licenseId
                    ?? "unknown"
                let display = columns.dropFirst().first { !$0.hasPrefix("[") && !$0.hasPrefix("*") }
                    ?? known?.displayName
                    ?? id
                let isDefault = columns.contains("*default") || known?.isDefault == true
                let isGated = line.localizedCaseInsensitiveContains("gated") || known?.isGated == true
                modelsByID[id] = HarnGuardModelInfo(
                    id: id,
                    displayName: display,
                    licenseId: license,
                    detail: known?.detail,
                    estimatedSizeBytes: known?.estimatedSizeBytes,
                    isDefault: isDefault,
                    isGated: isGated
                )
                currentModelID = id
                continue
            }

            if rawLine.hasPrefix("    "), let currentModelID {
                let existing = modelsByID[currentModelID]
                let known = knownModels[currentModelID]
                modelsByID[currentModelID] = HarnGuardModelInfo(
                    id: currentModelID,
                    displayName: existing?.displayName ?? known?.displayName ?? currentModelID,
                    licenseId: existing?.licenseId ?? known?.licenseId ?? "unknown",
                    detail: line,
                    estimatedSizeBytes: existing?.estimatedSizeBytes ?? known?.estimatedSizeBytes,
                    isDefault: existing?.isDefault ?? known?.isDefault ?? false,
                    isGated: existing?.isGated ?? known?.isGated ?? false,
                    isInstalled: existing?.isInstalled ?? false,
                    integrity: existing?.integrity ?? .notInstalled
                )
            }
        }

        for id in knownModels.keys where modelsByID[id] == nil {
            guard let known = knownModels[id] else { continue }
            modelsByID[id] = HarnGuardModelInfo(
                id: id,
                displayName: known.displayName,
                licenseId: known.licenseId,
                detail: known.detail,
                estimatedSizeBytes: known.estimatedSizeBytes,
                isDefault: known.isDefault,
                isGated: known.isGated
            )
        }

        let installed = parseInstalledModels(statusOutput: statusOutput)
        for (id, integrity) in installed {
            let known = knownModels[id]
            let existing = modelsByID[id]
            modelsByID[id] = HarnGuardModelInfo(
                id: id,
                displayName: existing?.displayName ?? known?.displayName ?? id,
                licenseId: existing?.licenseId ?? known?.licenseId ?? "unknown",
                detail: existing?.detail ?? known?.detail,
                estimatedSizeBytes: existing?.estimatedSizeBytes ?? known?.estimatedSizeBytes,
                isDefault: existing?.isDefault ?? known?.isDefault ?? false,
                isGated: existing?.isGated ?? known?.isGated ?? false,
                isInstalled: true,
                integrity: integrity
            )
        }

        return modelsByID.values.sorted { lhs, rhs in
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault && !rhs.isDefault }
            if lhs.isInstalled != rhs.isInstalled { return lhs.isInstalled && !rhs.isInstalled }
            return lhs.id < rhs.id
        }
    }

    private func runGuard(arguments: [String], projectRoot: String?) async throws -> HarnGuardCommandResult {
        let environment = runtimeEnvironment(projectRoot: projectRoot)
        let config = HarnVMConfig(extraEnvironment: environment)
        guard let binaryPath = binaryResolver(config) else {
            throw HarnGuardModelManagerError.binaryNotFound
        }
        return try await run(binaryPath: binaryPath, arguments: arguments, environment: environment)
    }

    private func run(
        binaryPath: String,
        arguments: [String],
        environment: [String: String]
    ) async throws -> HarnGuardCommandResult {
        let result = try await Self.runProcess(
            binaryPath: binaryPath,
            arguments: arguments,
            environment: environment
        )
        guard result.succeeded else {
            throw HarnGuardModelManagerError.commandFailed(arguments: arguments, result: result)
        }
        return result
    }

    private func runtimeEnvironment(projectRoot: String?) -> [String: String] {
        guard let projectRoot, !projectRoot.isEmpty else { return [:] }
        return HarnVMBridge.runtimeEnvironment(projectRoot: projectRoot)
    }

    private func stateDirectory(projectRoot: String?) -> String? {
        guard let projectRoot, !projectRoot.isEmpty else { return nil }
        return HarnVMBridge.runtimePaths(projectRoot: projectRoot)?.statePath("guard")
    }

    private static func runProcess(
        binaryPath: String,
        arguments: [String],
        environment: [String: String]
    ) async throws -> HarnGuardCommandResult {
        try await Task.detached(priority: .utility) {
            let process = Process()
            let tempDirectory = FileManager.default.temporaryDirectory
            let outputID = UUID().uuidString
            let stdoutURL = tempDirectory.appendingPathComponent("burin-guard-\(outputID).stdout")
            let stderrURL = tempDirectory.appendingPathComponent("burin-guard-\(outputID).stderr")
            _ = FileManager.default.createFile(atPath: stdoutURL.path, contents: nil)
            _ = FileManager.default.createFile(atPath: stderrURL.path, contents: nil)
            let stdout = try FileHandle(forWritingTo: stdoutURL)
            let stderr = try FileHandle(forWritingTo: stderrURL)
            defer {
                try? FileManager.default.removeItem(at: stdoutURL)
                try? FileManager.default.removeItem(at: stderrURL)
            }
            process.executableURL = URL(fileURLWithPath: binaryPath)
            process.arguments = arguments
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, override in override }
            process.standardOutput = stdout
            process.standardError = stderr
            try ChildProcessLaunch.launch(process)
            process.waitUntilExit()
            try stdout.close()
            try stderr.close()
            let stdoutText = String(data: (try? Data(contentsOf: stdoutURL)) ?? Data(), encoding: .utf8) ?? ""
            let stderrText = String(data: (try? Data(contentsOf: stderrURL)) ?? Data(), encoding: .utf8) ?? ""
            return HarnGuardCommandResult(
                exitCode: process.terminationStatus,
                stdout: stdoutText.trimmingCharacters(in: .whitespacesAndNewlines),
                stderr: stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }.value
    }

    private static func splitCatalogColumns(_ line: String) -> [String] {
        var columns: [String] = []
        var current = ""
        var pendingSpaces = 0

        for character in line {
            if character == " " {
                pendingSpaces += 1
                continue
            }

            if pendingSpaces >= 2 {
                let trimmed = current.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty {
                    columns.append(trimmed)
                }
                current = ""
            } else if pendingSpaces == 1, !current.isEmpty {
                current.append(" ")
            }
            pendingSpaces = 0
            current.append(character)
        }

        let trimmed = current.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty {
            columns.append(trimmed)
        }
        return columns
    }

    private static func parseInstalledModels(statusOutput: String) -> [String: HarnGuardModelIntegrity] {
        var installed: [String: HarnGuardModelIntegrity] = [:]
        var currentModelID: String?

        for rawLine in statusOutput.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("("), line != "No models installed." else { continue }

            if !rawLine.hasPrefix(" "), let id = line.components(separatedBy: " \u{2014} ").first, !id.isEmpty {
                currentModelID = id
                installed[id] = .unknown
                continue
            }

            if line.hasPrefix("integrity:"), let currentModelID {
                if line.localizedCaseInsensitiveContains("ok") {
                    installed[currentModelID] = .ok
                } else if line.localizedCaseInsensitiveContains("failed") {
                    installed[currentModelID] = .failed
                } else {
                    installed[currentModelID] = .unknown
                }
            }
        }
        return installed
    }
}
