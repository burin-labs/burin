//
//  EngineVersionProbe.swift
//  BurinApp
//
//  Asks the bundled or PATH-resolved Harn binary for its version string.
//  Used by the Debug menu's "Show Engine Version…" action to confirm
//  which on-disk VM binary the IDE will launch.
//

import Foundation
import BurinCore
import LSPClient

struct EngineVersionResult {
    let binaryPath: String
    let stdout: String
    let stderr: String
    let exitCode: Int32
}

struct EngineProcessOutput {
    let stdout: Data
    let stderr: Data
    let exitCode: Int32
}

enum EngineVersionProbeError: Error, LocalizedError {
    case binaryNotFound
    case launchFailed(String)

    var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            return String(localized: "Could not find the Harn binary. Run ./scripts/fetch-harn.sh or set BURIN_HARN_BINARY.")
        case .launchFailed(let message):
            return String(localized: "Failed to launch the Harn binary: \(message)")
        }
    }
}

enum EngineVersionProbe {
    /// Runs `<harn> --version` and returns stdout/stderr plus the exit code.
    static func run(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        findBinary: (HarnVMConfig) -> String? = HarnVMBridge.findHarnBinary,
        runProcess: (URL, [String]) throws -> EngineProcessOutput = defaultRunProcess
    ) throws -> EngineVersionResult {
        let config = HarnVMConfig(
            binaryPath: environment["BURIN_HARN_BINARY"],
            extraEnvironment: environment
        )
        guard let binaryPath = findBinary(config) else {
            throw EngineVersionProbeError.binaryNotFound
        }
        do {
            let output = try runProcess(URL(fileURLWithPath: binaryPath), ["--version"])
            return EngineVersionResult(
                binaryPath: binaryPath,
                stdout: String(data: output.stdout, encoding: .utf8) ?? "",
                stderr: String(data: output.stderr, encoding: .utf8) ?? "",
                exitCode: output.exitCode
            )
        } catch let error as EngineVersionProbeError {
            throw error
        } catch {
            throw EngineVersionProbeError.launchFailed(error.localizedDescription)
        }
    }

    static func summarize(_ result: EngineVersionResult) -> String {
        let lines = [result.stdout, result.stderr]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let body = lines.isEmpty ? "(no output)" : lines.joined(separator: "\n")
        return "[harn] \(result.binaryPath)\n\n\(body)"
    }
}

private func defaultRunProcess(executable: URL, arguments: [String]) throws -> EngineProcessOutput {
    let process = Process()
    let stdout = Pipe()
    let stderr = Pipe()
    process.executableURL = executable
    process.arguments = arguments
    process.standardOutput = stdout
    process.standardError = stderr
    try ChildProcessLaunch.launch(process)
    let outData = stdout.fileHandleForReading.readDataToEndOfFile()
    let errData = stderr.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return EngineProcessOutput(stdout: outData, stderr: errData, exitCode: process.terminationStatus)
}
