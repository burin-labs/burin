//
//  BoundedCLIProcessRunner.swift
//  burin
//
//  Bounded helper for short-lived CLI subprocesses.
//

import BurinCore
import Foundation
import LSPClient

struct BoundedCLIProcessResult: Equatable, Sendable {
    let output: String
    let exitCode: Int32
}

struct BoundedCLIProcessInvocation: Sendable {
    let binaryPath: String
    let arguments: [String]
    let projectRoot: String
    let environment: [String: String]
    let timeoutSeconds: TimeInterval
    let maximumLineBytes: Int

    init(
        binaryPath: String,
        arguments: [String],
        projectRoot: String,
        environment: [String: String],
        timeoutSeconds: TimeInterval,
        maximumLineBytes: Int = 64 * 1024
    ) {
        self.binaryPath = binaryPath
        self.arguments = arguments
        self.projectRoot = projectRoot
        self.environment = environment
        self.timeoutSeconds = timeoutSeconds
        self.maximumLineBytes = max(1024, maximumLineBytes)
    }
}

enum BoundedCLIProcessRunner {
    static func run(
        binaryPath: String,
        arguments: [String],
        projectRoot: String,
        environment: [String: String],
        timeoutSeconds: TimeInterval = 10,
        endsWhenCancelled: Bool = false
    ) async -> BoundedCLIProcessResult {
        let child = RunningChild()
        return await withTaskCancellationHandler {
            await Task.detached(priority: .utility) {
                runBlocking(
                    BoundedCLIProcessInvocation(
                        binaryPath: binaryPath, arguments: arguments, projectRoot: projectRoot,
                        environment: environment, timeoutSeconds: timeoutSeconds
                    ),
                    child: child
                )
            }.value
        } onCancel: {
            if endsWhenCancelled { child.terminate(grace: 1) }
        }
    }

    /// Run a long-lived Harn command while delivering stdout one line at a
    /// time. Stderr is intentionally discarded: interactive connector setup
    /// publishes its safe product contract as typed stdout events, while raw
    /// provider diagnostics must not enter Burin conversation state.
    ///
    /// Cancelling the calling task terminates the child.
    static func runStreamingStandardOutput(
        _ invocation: BoundedCLIProcessInvocation,
        onLine: @escaping @Sendable (String) -> Void
    ) async -> BoundedCLIProcessResult {
        let child = RunningChild()
        return await withTaskCancellationHandler {
            await Task.detached(priority: .utility) {
                runStreamingBlocking(
                    invocation,
                    child: child,
                    onLine: onLine
                )
            }.value
        } onCancel: {
            child.terminate()
        }
    }

    /// The running child, so a cancel that races its launch still stops it.
    private final class RunningChild: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false

        /// Returns false when the run was cancelled before the child started.
        func attach(_ process: Process) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            self.process = process
            return !cancelled
        }

        /// SIGTERM, then SIGKILL if the child is still running after a grace period.
        func terminate(grace: TimeInterval = 5) {
            lock.lock()
            cancelled = true
            let process = process
            lock.unlock()
            guard let process, process.isRunning else { return }
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + grace) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
    }

    private static func runBlocking(
        _ invocation: BoundedCLIProcessInvocation, child: RunningChild
    ) -> BoundedCLIProcessResult {
        var commandEnvironment = invocation.environment
        commandEnvironment["TERM"] = commandEnvironment["TERM"] ?? "dumb"
        commandEnvironment["LANG"] = commandEnvironment["LANG"] ?? "en_US.UTF-8"
        switch SubprocessDrain.capture(
            executable: invocation.binaryPath, arguments: invocation.arguments,
            currentDirectory: invocation.projectRoot, environment: commandEnvironment,
            timeout: invocation.timeoutSeconds, outputMode: .combined,
            onLaunch: { if !child.attach($0) { $0.terminate() } }
        ) {
        case .success(let result):
            return completedResult(capturedOutput: result.stdout, exitCode: result.exitCode)
        case .failure(let failure):
            if case .timedOut = failure.error {
                return timeoutResult(capturedOutput: failure.output.stdout)
            }
            let message: String
            if case .launchFailed(let detail) = failure.error {
                message = detail
            } else {
                message = failure.error.localizedDescription + "\n" + failure.output.stdout
            }
            return completedResult(capturedOutput: message, exitCode: -1)
        }
    }

    private static func runStreamingBlocking(
        _ invocation: BoundedCLIProcessInvocation,
        child: RunningChild,
        onLine: @escaping @Sendable (String) -> Void
    ) -> BoundedCLIProcessResult {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: invocation.binaryPath)
        process.arguments = invocation.arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        process.currentDirectoryURL = URL(fileURLWithPath: invocation.projectRoot)
        var commandEnvironment = invocation.environment
        commandEnvironment["TERM"] = "dumb"
        if commandEnvironment["LANG"] == nil {
            commandEnvironment["LANG"] = "en_US.UTF-8"
        }
        process.environment = commandEnvironment

        let readerFinished = DispatchSemaphore(value: 0)
        let readerQueue = DispatchQueue(label: "harn-cli-process-runner.streaming-reader")
        let fileHandle = pipe.fileHandleForReading
        readerQueue.async {
            readStreamingLines(
                from: fileHandle,
                maximumLineBytes: invocation.maximumLineBytes,
                onLine: onLine
            )
            readerFinished.signal()
        }

        let completed = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in completed.signal() }
        do {
            try ChildProcessLaunch.launch(process)
        } catch {
            try? pipe.fileHandleForWriting.close()
            readerFinished.wait()
            return completedResult(capturedOutput: "Could not start Harn CLI.", exitCode: -1)
        }
        try? pipe.fileHandleForWriting.close()
        if !child.attach(process) { process.terminate() }

        let timeout = DispatchTimeInterval.milliseconds(Int(invocation.timeoutSeconds * 1000))
        if completed.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = completed.wait(timeout: .now() + .seconds(1))
            readerFinished.wait()
            return BoundedCLIProcessResult(
                output: "Timed out while setting up the connected service.",
                exitCode: -1
            )
        }
        readerFinished.wait()
        return BoundedCLIProcessResult(output: "", exitCode: process.terminationStatus)
    }

    private static func readStreamingLines(
        from fileHandle: FileHandle,
        maximumLineBytes: Int,
        onLine: @escaping @Sendable (String) -> Void
    ) {
        var pending = Data()
        var discardingOversizedLine = false
        let oversizedLineMarker = "__BURIN_OVERSIZED_HARN_OUTPUT_LINE__"
        let invalidUTF8Marker = "__BURIN_INVALID_UTF8_HARN_OUTPUT_LINE__"
        while true {
            let chunk = fileHandle.nextOutput()
            if chunk.isEmpty {
                break
            }
            var remaining = chunk
            if discardingOversizedLine {
                guard let newline = remaining.firstIndex(of: 0x0A) else { continue }
                remaining.removeSubrange(...newline)
                discardingOversizedLine = false
            }
            pending.append(remaining)
            while let newline = pending.firstIndex(of: 0x0A) {
                let lineData = pending[..<newline]
                pending.removeSubrange(...newline)
                if lineData.count > maximumLineBytes {
                    onLine(oversizedLineMarker)
                } else if !lineData.isEmpty {
                    onLine(String(data: Data(lineData), encoding: .utf8) ?? invalidUTF8Marker)
                }
            }
            if pending.count > maximumLineBytes {
                pending.removeAll(keepingCapacity: false)
                discardingOversizedLine = true
                onLine(oversizedLineMarker)
            }
        }
        if !discardingOversizedLine, !pending.isEmpty {
            onLine(String(data: pending, encoding: .utf8) ?? invalidUTF8Marker)
        }
    }

    static func redactedProcessOutput(_ text: String) -> String {
        CredentialSecretValueRedactor.redactValues(in: text)
    }

    static func completedResult(capturedOutput: String, exitCode: Int32) -> BoundedCLIProcessResult {
        BoundedCLIProcessResult(
            output: redactedProcessOutput(capturedOutput.trimmingCharacters(in: .whitespacesAndNewlines)),
            exitCode: exitCode
        )
    }

    static func timeoutResult(capturedOutput: String) -> BoundedCLIProcessResult {
        let detail = redactedProcessOutput(capturedOutput.trimmingCharacters(in: .whitespacesAndNewlines))
        let suffix = detail.isEmpty ? "" : "\n\(detail)"
        return BoundedCLIProcessResult(output: "Timed out while running CLI.\(suffix)", exitCode: -1)
    }
}
