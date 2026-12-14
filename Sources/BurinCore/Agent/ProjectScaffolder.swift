//
//  ProjectScaffolder.swift
//  BurinCore
//
//  Orchestrates project scaffolding by invoking a skill's
//  `scripts/setup.sh` (required) and `scripts/post-setup.sh` (optional)
//  bundled beside its SKILL.md file. Replaces the old per-JSON-step
//  runner — setup is now a single shell entry point per skill.
//

import Foundation
import LSPClient

public class ProjectScaffolder {

    public struct ScaffoldRequest {
        public let skill: BurinSkill
        public let projectName: String
        public let parentDirectory: String

        public init(skill: BurinSkill, projectName: String, parentDirectory: String) {
            self.skill = skill
            self.projectName = projectName
            self.parentDirectory = parentDirectory
        }
    }

    public struct ScaffoldResult {
        public let projectPath: String
        public let success: Bool
        public let suggestedOpenFile: String?

        public init(projectPath: String, success: Bool, suggestedOpenFile: String?) {
            self.projectPath = projectPath
            self.success = success
            self.suggestedOpenFile = suggestedOpenFile
        }
    }

    /// Scaffold a project from a skill. Streams progress to `progress`.
    public static func scaffold(
        _ request: ScaffoldRequest,
        progress: @escaping @Sendable (String) -> Void
    ) async throws -> ScaffoldResult {
        let resolved = request.skill.resolvePlaceholders(
            projectName: request.projectName,
            parentDirectory: request.parentDirectory
        )
        let projectPath = resolved.projectPath
        let fm = FileManager.default

        progress("Creating project directory…")
        if !fm.fileExists(atPath: request.parentDirectory) {
            try fm.createDirectory(atPath: request.parentDirectory, withIntermediateDirectories: true)
        }

        var allSuccess = true

        if let setupScript = request.skill.setupScriptPath {
            progress("Running setup.sh…")
            do {
                try await runShellScript(
                    script: setupScript,
                    arguments: [request.projectName, request.parentDirectory],
                    workingDirectory: request.parentDirectory,
                    timeout: 300
                )
            } catch {
                allSuccess = false
                progress("  \u{2717} setup.sh failed: \(error.localizedDescription)")
            }
        } else {
            progress("No setup.sh (skill has no setup steps).")
        }

        if allSuccess, let postScript = request.skill.postSetupScriptPath {
            progress("Running post-setup.sh…")
            do {
                try await runShellScript(
                    script: postScript,
                    arguments: [projectPath],
                    workingDirectory: projectPath,
                    timeout: 120
                )
            } catch {
                // post-setup failures are never fatal — the skill authors mark
                // every step inside post-setup.sh with `|| true` already.
                progress("  \u{26A0} post-setup.sh failed: \(error.localizedDescription)")
            }
        }

        progress(allSuccess ? "Project created successfully." : "Project created with some errors.")

        return ScaffoldResult(
            projectPath: projectPath,
            success: allSuccess,
            suggestedOpenFile: resolved.suggestedOpenFile.map {
                (projectPath as NSString).appendingPathComponent($0)
            }
        )
    }

    // MARK: - Shell execution

    private static func runShellScript(
        script: String,
        arguments: [String],
        workingDirectory: String,
        timeout: Int
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let process = Process()
            let cmd = ([script] + arguments.map { shellEscape($0) }).joined(separator: " ")
            let invocation = ShellPathResolver.invocation(for: cmd, login: true)
            process.executableURL = URL(fileURLWithPath: invocation.executablePath)
            process.arguments = invocation.arguments
            process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice

            // `DispatchWorkItem.cancel()` is documented thread-safe, so capturing
            // it into the `@Sendable` terminationHandler is race-free even though
            // `DispatchWorkItem` is not itself `Sendable`.
            nonisolated(unsafe) let timeoutItem = DispatchWorkItem {
                if process.isRunning { process.terminate() }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(timeout), execute: timeoutItem)

            process.terminationHandler = { proc in
                timeoutItem.cancel()
                if proc.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: ScaffoldError.stepFailed(
                        command: script,
                        exitCode: proc.terminationStatus
                    ))
                }
            }

            do {
                try ChildProcessLaunch.launch(process)
            } catch {
                timeoutItem.cancel()
                continuation.resume(throwing: error)
            }
        }
    }

    private static func shellEscape(_ s: String) -> String {
        "'\(s.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}

public enum ScaffoldError: LocalizedError {
    case stepFailed(command: String, exitCode: Int32)

    public var errorDescription: String? {
        switch self {
        case .stepFailed(let command, let exitCode):
            let truncated = command.count > 60 ? String(command.prefix(60)) + "..." : command
            return "Command failed (exit \(exitCode)): \(truncated)"
        }
    }
}
