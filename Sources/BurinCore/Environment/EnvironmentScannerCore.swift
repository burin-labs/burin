//
//  EnvironmentScannerCore.swift
//  BurinCore
//
//  Cross-platform environment scanner. Shells out to each catalog entry's
//  `checkCommand`, parses the version string, and resolves the binary path
//  via the platform executable lookup command. The AppKit `EnvironmentScanner`
//  in BurinApp wraps this for SwiftUI observation.
//

import Foundation

public struct ShellExecutionResult: Sendable {
    /// The process exit code, or -1 when capture or timeout handling fails.
    public let exitCode: Int32
    public let output: String
}

/// Abstraction over process launching so tests can stub the environment.
public protocol EnvironmentShell: Sendable {
    func run(_ command: String, timeoutSeconds: TimeInterval) async -> ShellExecutionResult?
}

public struct DefaultEnvironmentShell: EnvironmentShell, Sendable {
    public init() {}

    public func run(_ command: String, timeoutSeconds: TimeInterval) async -> ShellExecutionResult? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let invocation = ShellPathResolver.invocation(for: command, login: true)
                let output: SubprocessDrainResult
                switch SubprocessDrain.capture(
                    executable: invocation.executablePath,
                    arguments: invocation.arguments,
                    currentDirectory: nil,
                    environment: nil,
                    timeout: timeoutSeconds,
                    standardInput: .inherit,
                    outputMode: .combined
                ) {
                case .success(let result):
                    output = result
                case .failure(let failure):
                    switch failure.error {
                    case .launchFailed, .unreviewedSandboxBypass:
                        continuation.resume(returning: nil)
                        return
                    default:
                        output = failure.output
                    }
                }
                continuation.resume(returning: ShellExecutionResult(
                    exitCode: output.exitCode,
                    output: output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                ))
            }
        }
    }

}

/// Detection for the macOS IDE, delegated to the shared Harn detector.
///
/// bc#8991: this used to run its own probe loop in Swift while the TUI ran a
/// different one, so one question had two answers and the surface that needed
/// it most got an empty array. The probing now happens once, in
/// `lib/host/env-detect.harn`, reached through `workspace/env-readonly.harn`.
/// Installing a tool stays here, because that is a mutation of the user's
/// machine rather than a fact about it, and it is Burin's to own.
public struct EnvironmentScannerCore: Sendable {
    public let shell: EnvironmentShell
    public let host: HostOS
    public let projectRoot: String

    public init(
        shell: EnvironmentShell = DefaultEnvironmentShell(),
        host: HostOS = .current,
        projectRoot: String = FileManager.default.currentDirectoryPath
    ) {
        self.shell = shell
        self.host = host
        self.projectRoot = projectRoot
    }

    // MARK: Public API

    /// Every catalog tool, detected. Empty when the detector could not be run
    /// at all; `scanResult()` distinguishes that from a machine with no tools.
    public func scanAll() async -> [DetectedTool] {
        await scanResult() ?? []
    }

    /// Every catalog tool, or nil when the detector could not be run.
    ///
    /// The nil is the whole point of bc#8991. An empty list is a legitimate
    /// answer for a machine with nothing installed, so a caller that cannot
    /// tell the two apart reports "no tools" for a detector that never ran.
    public func scanResult() async -> [DetectedTool]? {
        let root = projectRoot
        return await Task.detached(priority: .userInitiated) {
            EnvironmentPipeline.scanTools(projectRoot: root)
        }.value
    }

    public func scan(toolId: String) async -> DetectedTool? {
        guard EnvironmentCatalog.definition(id: toolId) != nil else { return nil }
        let root = projectRoot
        let detected = await Task.detached(priority: .userInitiated) {
            EnvironmentPipeline.scanTools(projectRoot: root, toolIds: [toolId])
        }.value
        return detected?.first { $0.id == toolId }
    }

    /// Run the install command for `toolId` on the current host. Returns the
    /// post-install detected tool (callers typically want to show the new
    /// status). `nil` when no command is defined for this host.
    public func install(toolId: String) async -> DetectedTool? {
        guard let def = EnvironmentCatalog.definition(id: toolId) else { return nil }
        guard let command = def.installCommands.command(for: host) else { return nil }
        _ = await shell.run(command, timeoutSeconds: 300)
        return await scan(toolId: def.id)
    }
}
