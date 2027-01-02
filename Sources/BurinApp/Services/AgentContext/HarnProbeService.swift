//
//  HarnProbeService.swift
//  burin
//
//  Thin IDE adapter for Harn's structured probe primitive.
//

import Foundation
import BurinCore

struct HarnProbeEvidence: Codable, Equatable {
    let command: String?
    let durationMS: Int?
    let exitCode: Int?
    let snippet: String?
    let stdout: String?
    let stderr: String?
    let traceID: String?

    enum CodingKeys: String, SnakeCaseCodingKey {
        case command, durationMS, exitCode, snippet, stdout, stderr, traceID
    }
}

struct HarnProbeResult: Codable, Equatable {
    let schema: String
    let kind: String
    let outcome: String
    let observed: String
    let factID: String?
    let assertedAt: String?
    let evidence: HarnProbeEvidence?

    var passed: Bool {
        outcome == "pass"
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schema, kind, outcome, observed, factID, assertedAt, evidence
    }
}

enum HarnProbeServiceError: LocalizedError, Equatable {
    case emptyFragment
    case harnBinaryNotFound
    case commandFailed(exitCode: Int32, output: String)
    case missingJSONOutput(String)
    case invalidJSONOutput(String)
    case couldNotWriteScript(String)

    var errorDescription: String? {
        switch self {
        case .emptyFragment:
            return String(localized: "Select a code fragment before running a probe.")
        case .harnBinaryNotFound:
            return String(localized: "Harn binary not found.")
        case .commandFailed(let exitCode, let output):
            return String(localized: "Harn probe failed with exit code \(exitCode): \(output)")
        case .missingJSONOutput(let output):
            return String(localized: "Harn probe did not emit a JSON result: \(output)")
        case .invalidJSONOutput(let output):
            return String(localized: "Harn probe emitted an invalid JSON result: \(output)")
        case .couldNotWriteScript(let detail):
            return String(localized: "Could not prepare Harn probe script: \(detail)")
        }
    }
}

struct HarnProbeService {
    typealias BinaryResolver = (HarnVMConfig) -> String?
    typealias CommandRunner = (
        _ binaryPath: String,
        _ arguments: [String],
        _ projectRoot: String,
        _ environment: [String: String],
        _ timeoutSeconds: TimeInterval
    ) async -> BoundedCLIProcessResult

    private let binaryResolver: BinaryResolver
    private let commandRunner: CommandRunner

    init(
        binaryResolver: @escaping BinaryResolver = HarnVMBridge.findHarnBinary,
        commandRunner: @escaping CommandRunner = { binaryPath, arguments, projectRoot, environment, timeoutSeconds in
            await BoundedCLIProcessRunner.run(
                binaryPath: binaryPath,
                arguments: arguments,
                projectRoot: projectRoot,
                environment: environment,
                timeoutSeconds: timeoutSeconds
            )
        }
    ) {
        self.binaryResolver = binaryResolver
        self.commandRunner = commandRunner
    }

    func runTypecheck(
        fragment: String,
        projectRoot: String,
        timeoutSeconds: TimeInterval = 10
    ) async throws -> HarnProbeResult {
        let trimmed = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw HarnProbeServiceError.emptyFragment }

        let runtimeEnvironment = HarnVMBridge.runtimeEnvironment(projectRoot: projectRoot)
        guard let binaryPath = binaryResolver(HarnVMConfig(extraEnvironment: runtimeEnvironment)) else {
            throw HarnProbeServiceError.harnBinaryNotFound
        }

        let tmpDirectory = URL(fileURLWithPath: projectRoot, isDirectory: true)
            .appendingPathComponent(".burin/tmp", isDirectory: true)
        do {
            try BurinGitignoreManager.ensureProjectBurinSubdirectory(
                projectRoot: projectRoot,
                relativePath: "tmp"
            )
        } catch {
            throw HarnProbeServiceError.couldNotWriteScript(error.localizedDescription)
        }

        let script = ".burin/tmp/harn-probe-\(UUID().uuidString).harn"
        let scriptURL = URL(fileURLWithPath: projectRoot, isDirectory: true).appendingPathComponent(script)
        do {
            let text = try buildTypecheckScript(fragment: trimmed, harnBinary: binaryPath)
            try ProjectHousekeeping.write(Data(text.utf8), to: script, in: projectRoot)
        } catch {
            throw HarnProbeServiceError.couldNotWriteScript(error.localizedDescription)
        }
        defer { try? ProjectHousekeeping.removeFile(script, in: projectRoot) }

        var environment = ProcessInfo.processInfo.environment
        for (key, value) in runtimeEnvironment {
            environment[key] = value
        }
        environment["TMPDIR"] = tmpDirectory.path

        let result = await commandRunner(
            binaryPath,
            ["run", scriptURL.path],
            projectRoot,
            environment,
            timeoutSeconds
        )
        guard result.exitCode == 0 else {
            throw HarnProbeServiceError.commandFailed(exitCode: result.exitCode, output: result.output)
        }
        guard let jsonLine = lastJSONObjectLine(in: result.output) else {
            throw HarnProbeServiceError.missingJSONOutput(result.output)
        }
        guard let data = jsonLine.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(HarnProbeResult.self, from: data) else {
            throw HarnProbeServiceError.invalidJSONOutput(jsonLine)
        }
        return decoded
    }

    private func buildTypecheckScript(fragment: String, harnBinary: String) throws -> String {
        """
        import { probe_typecheck } from "std/agent/probe"
        let result = probe_typecheck(\(try harnStringLiteral(fragment)), {
          scope: "project",
          harn_binary: \(try harnStringLiteral(harnBinary))
        })
        __io_println(json_stringify(result))
        """
    }

    private func harnStringLiteral(_ value: String) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(value)
        return String(data: data, encoding: .utf8) ?? "\"\""
    }

    private func lastJSONObjectLine(in output: String) -> String? {
        output
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .last { $0.hasPrefix("{") && $0.hasSuffix("}") }
    }
}
