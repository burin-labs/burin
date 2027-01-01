//
//  WorktreeLifecycleRunner.swift
//  burin
//
//  Executes user-editable setup and teardown hooks for linked worktrees.
//

import Foundation
import BurinCore
import LSPClient

struct WorktreeLifecycleCommandReceipt: Codable, Equatable, Sendable {
    var phase: WorktreeLifecyclePhase
    var commandID: String
    var label: String
    var command: String
    var workingDirectory: String
    var exitCode: Int32
    var output: String
    var startedAt: Date
    var durationSeconds: Double
    var timedOut: Bool

    var isSuccessful: Bool {
        exitCode == 0 && !timedOut
    }
}

struct WorktreeLifecycleRunResult: Equatable, Sendable {
    var phase: WorktreeLifecyclePhase
    var receipts: [WorktreeLifecycleCommandReceipt]
    var validationErrors: [String]
    var skippedReason: String?

    var isSuccessful: Bool {
        validationErrors.isEmpty && receipts.allSatisfy(\.isSuccessful)
    }

    var executedCount: Int {
        receipts.count
    }

    var failureSummary: String? {
        if let firstValidationError = validationErrors.first {
            return firstValidationError
        }
        guard let failed = receipts.first(where: { !$0.isSuccessful }) else {
            return nil
        }
        let detail = failed.output.trimmingCharacters(in: .whitespacesAndNewlines)
        if detail.isEmpty {
            return "\(failed.label) exited with code \(failed.exitCode)."
        }
        return "\(failed.label) exited with code \(failed.exitCode): \(detail)"
    }
}

private struct WorktreeLifecycleProcessHandles {
    var process: Process
    var pipe: Pipe
    var output: WorktreeLifecycleOutputBuffer
    var readerFinished: DispatchSemaphore
    var completed: DispatchSemaphore
}

private struct WorktreeLifecycleCommandOutcome {
    var exitCode: Int32
    var output: String
    var timedOut: Bool
}

enum WorktreeLifecycleRunner {
    private static let receiptFileName = "worktree-lifecycle-runs.jsonl"

    static func receiptPath(projectRoot: String) -> String {
        let burinDir = (projectRoot as NSString).appendingPathComponent(".burin")
        return (burinDir as NSString).appendingPathComponent(receiptFileName)
    }

    static func latestReceipt(projectRoot: String) -> WorktreeLifecycleCommandReceipt? {
        let path = receiptPath(projectRoot: projectRoot)
        guard let data = FileManager.default.contents(atPath: path),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return text.split(separator: "\n")
            .reversed()
            .compactMap { line in
                try? decoder.decode(
                    WorktreeLifecycleCommandReceipt.self,
                    from: Data(line.utf8)
                )
            }
            .first
    }

    static func run(
        phase: WorktreeLifecyclePhase,
        projectRoot: String,
        sourceRoot: String? = nil
    ) async -> WorktreeLifecycleRunResult {
        await Task.detached(priority: .utility) {
            guard WorkspaceTrustStore.shared.allowsProjectPrograms(in: projectRoot) else {
                return WorktreeLifecycleRunResult(
                    phase: phase, receipts: [], validationErrors: [ProjectPrograms.needsTrustMessage]
                )
            }
            return runBlocking(phase: phase, projectRoot: projectRoot, sourceRoot: sourceRoot)
        }.value
    }

    static func runBlocking(
        phase: WorktreeLifecyclePhase,
        projectRoot: String,
        sourceRoot: String? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) -> WorktreeLifecycleRunResult {
        let fileManager = FileManager.default
        let standardizedRoot = (projectRoot as NSString).standardizingPath

        let plan: WorktreeLifecyclePlan
        do {
            let planPath = WorktreeLifecyclePlanStore.path(projectRoot: standardizedRoot)
            if fileManager.fileExists(atPath: planPath) {
                plan = try WorktreeLifecyclePlanStore.load(
                    projectRoot: standardizedRoot,
                    fileManager: fileManager
                )
            } else if phase == .teardown {
                return WorktreeLifecycleRunResult(
                    phase: phase,
                    receipts: [],
                    validationErrors: [],
                    skippedReason: "No lifecycle plan."
                )
            } else {
                plan = try WorktreeLifecyclePlanStore.loadOrCreateDefault(
                    projectRoot: standardizedRoot,
                    fileManager: fileManager
                )
            }
        } catch {
            return WorktreeLifecycleRunResult(
                phase: phase,
                receipts: [],
                validationErrors: [error.localizedDescription],
                skippedReason: nil
            )
        }

        let commands = WorktreeLifecyclePlanStore.commands(in: plan, phase: phase)
        guard !commands.isEmpty else {
            return WorktreeLifecycleRunResult(
                phase: phase,
                receipts: [],
                validationErrors: [],
                skippedReason: plan.enabled ? "No enabled \(phase.rawValue) commands." : "Lifecycle plan disabled."
            )
        }

        let validationErrors = commands.compactMap(WorktreeLifecyclePlanStore.validate)
        guard validationErrors.isEmpty else {
            return WorktreeLifecycleRunResult(
                phase: phase,
                receipts: [],
                validationErrors: validationErrors,
                skippedReason: nil
            )
        }

        var receipts: [WorktreeLifecycleCommandReceipt] = []
        for command in commands {
            let receipt = runCommand(
                command,
                phase: phase,
                projectRoot: standardizedRoot,
                sourceRoot: sourceRoot,
                now: now
            )
            receipts.append(receipt)
            append(receipt: receipt, projectRoot: standardizedRoot, fileManager: fileManager)
            if !receipt.isSuccessful {
                break
            }
        }

        return WorktreeLifecycleRunResult(
            phase: phase,
            receipts: receipts,
            validationErrors: [],
            skippedReason: nil
        )
    }

    private static func runCommand(
        _ command: WorktreeLifecycleCommand,
        phase: WorktreeLifecyclePhase,
        projectRoot: String,
        sourceRoot: String?,
        now: @escaping @Sendable () -> Date
    ) -> WorktreeLifecycleCommandReceipt {
        let startedAt = now()
        let workingDirectory = absoluteWorkingDirectory(
            projectRoot: projectRoot,
            relativePath: command.workingDirectory
        )
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: workingDirectory, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return receipt(
                phase: phase,
                command: command,
                outcome: WorktreeLifecycleCommandOutcome(
                    exitCode: -1,
                    output: "Working directory does not exist: \(command.workingDirectory)",
                    timedOut: false
                ),
                startedAt: startedAt,
                now: now
            )
        }

        let handles = processHandles(
            command: command,
            workingDirectory: workingDirectory,
            projectRoot: projectRoot,
            sourceRoot: sourceRoot
        )

        do {
            try ChildProcessLaunch.launch(handles.process)
        } catch {
            try? handles.pipe.fileHandleForWriting.close()
            handles.readerFinished.wait()
            return receipt(
                phase: phase,
                command: command,
                outcome: WorktreeLifecycleCommandOutcome(
                    exitCode: -1,
                    output: redacted(error.localizedDescription),
                    timedOut: false
                ),
                startedAt: startedAt,
                now: now
            )
        }

        try? handles.pipe.fileHandleForWriting.close()
        let running = RunningProjectPrograms.shared.add(from: projectRoot, child: handles.process.processIdentifier).id
        let timedOut = waitForProcess(
            handles.process,
            completed: handles.completed,
            timeoutSeconds: command.timeoutSeconds
        )
        handles.readerFinished.wait()
        let lostTrust = !RunningProjectPrograms.shared.remove(running)

        let text = handles.output.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let timeoutPrefix = timedOut ? "Timed out after \(command.timeoutSeconds)s.\n" : ""
        return receipt(
            phase: phase,
            command: command,
            outcome: WorktreeLifecycleCommandOutcome(
                exitCode: timedOut ? -1 : handles.process.terminationStatus,
                output: lostTrust ? ProjectPrograms.needsTrustMessage : redacted(timeoutPrefix + text),
                timedOut: timedOut
            ),
            startedAt: startedAt,
            now: now
        )
    }

    private static func processHandles(
        command: WorktreeLifecycleCommand,
        workingDirectory: String,
        projectRoot: String,
        sourceRoot: String?
    ) -> WorktreeLifecycleProcessHandles {
        let process = Process()
        let pipe = Pipe()
        let output = WorktreeLifecycleOutputBuffer()
        let environment = lifecycleEnvironment(
            command: command,
            projectRoot: projectRoot,
            sourceRoot: sourceRoot
        )
        let invocation = ShellPathResolver.invocation(
            for: command.command,
            login: true,
            environment: environment
        )

        process.executableURL = URL(fileURLWithPath: invocation.executablePath)
        process.arguments = invocation.arguments
        process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
        process.standardOutput = pipe
        process.standardError = pipe
        process.environment = environment

        let fileHandle = pipe.fileHandleForReading
        let readerFinished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            while true {
                let chunk = fileHandle.nextOutput()
                if chunk.isEmpty { break }
                output.append(chunk)
            }
            readerFinished.signal()
        }

        let completed = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            completed.signal()
        }

        return WorktreeLifecycleProcessHandles(
            process: process,
            pipe: pipe,
            output: output,
            readerFinished: readerFinished,
            completed: completed
        )
    }

    private static func waitForProcess(
        _ process: Process,
        completed: DispatchSemaphore,
        timeoutSeconds: Int
    ) -> Bool {
        let timeout = DispatchTimeInterval.milliseconds(timeoutSeconds * 1_000)
        if completed.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = completed.wait(timeout: .now() + .seconds(1))
            return true
        }
        return false
    }

    private static func receipt(
        phase: WorktreeLifecyclePhase,
        command: WorktreeLifecycleCommand,
        outcome: WorktreeLifecycleCommandOutcome,
        startedAt: Date,
        now: @escaping @Sendable () -> Date
    ) -> WorktreeLifecycleCommandReceipt {
        return WorktreeLifecycleCommandReceipt(
            phase: phase,
            commandID: command.id,
            label: command.label,
            command: command.command,
            workingDirectory: command.workingDirectory,
            exitCode: outcome.exitCode,
            output: outcome.output,
            startedAt: startedAt,
            durationSeconds: max(0, now().timeIntervalSince(startedAt)),
            timedOut: outcome.timedOut
        )
    }

    private static func lifecycleEnvironment(
        command: WorktreeLifecycleCommand,
        projectRoot: String,
        sourceRoot: String?
    ) -> [String: String] {
        let sourceRoot = sourceRoot ?? projectRoot
        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = environment["TERM"] ?? "dumb"
        environment["LANG"] = environment["LANG"] ?? "en_US.UTF-8"
        environment["BURIN_PROJECT_ROOT"] = projectRoot
        environment["BURIN_WORKTREE_ROOT"] = projectRoot
        environment["BURIN_SOURCE_ROOT"] = sourceRoot
        environment["ROOT_WORKSPACE_PATH"] = sourceRoot
        for (key, value) in command.environment where !key.isEmpty {
            environment[key] = value
        }
        return environment
    }

    private static func absoluteWorkingDirectory(projectRoot: String, relativePath: String) -> String {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != "." else { return projectRoot }
        return (projectRoot as NSString).appendingPathComponent(trimmed)
    }

    private static func append(
        receipt: WorktreeLifecycleCommandReceipt,
        projectRoot: String,
        fileManager: FileManager
    ) {
        let burinDir = (projectRoot as NSString).appendingPathComponent(".burin")
        let path = receiptPath(projectRoot: projectRoot)
        do {
            if !fileManager.fileExists(atPath: burinDir) {
                try BurinGitignoreManager.ensureProjectBurinDirectory(projectRoot: projectRoot)
            }
            if !fileManager.fileExists(atPath: path) {
                _ = fileManager.createFile(atPath: path, contents: nil)
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            var data = try encoder.encode(receipt)
            data.append(0x0A)
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
            try handle.close()
        } catch {
            AppLogger.shared.warn("worktree_lifecycle_receipt_write_failed", data: [
                "projectRoot": projectRoot,
                "error": error.localizedDescription
            ])
        }
    }

    private static func redacted(_ text: String) -> String {
        CredentialSecretValueRedactor.redactValues(in: text)
    }
}

private final class WorktreeLifecycleOutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    var string: String {
        lock.lock()
        defer { lock.unlock() }
        return String(data: data, encoding: .utf8) ?? ""
    }

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }
}
