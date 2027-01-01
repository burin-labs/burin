//
//  SubprocessDrain.swift
//  BurinCore
//
//  Shared Process+Pipe drain helper. Several Burin subsystems shell out
//  to long-running tools (`harn run`, `harn workflow preview`, …) and
//  every one of them has to drain stdout/stderr concurrently to avoid
//  the Foundation pipe-fill deadlock that hits when the child emits
//  more than ~16-64KB before exiting. This consolidates that loop in
//  one place so callers only specify their command, environment, and
//  timeout.
//

import Foundation
import LSPClient
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public struct SubprocessDrainResult: Sendable {
    public let exitCode: Int32
    public let terminationReason: Process.TerminationReason
    public let stdoutData: Data
    public let stderrData: Data

    public var stdout: String { String(data: stdoutData, encoding: .utf8) ?? "" }
    public var stderr: String { String(data: stderrData, encoding: .utf8) ?? "" }

    public init(exitCode: Int32, stdout: String, stderr: String, terminationReason: Process.TerminationReason = .exit) {
        self.init(exitCode: exitCode, stdoutData: Data(stdout.utf8), stderrData: Data(stderr.utf8), terminationReason: terminationReason)
    }

    public init(exitCode: Int32, stdoutData: Data, stderrData: Data, terminationReason: Process.TerminationReason = .exit) {
        self.exitCode = exitCode
        self.terminationReason = terminationReason
        self.stdoutData = stdoutData
        self.stderrData = stderrData
    }

    public var combinedOutput: String {
        [stdout, stderr]
            .filter { !$0.isEmpty }
            .joined(separator: stdout.isEmpty || stderr.isEmpty ? "" : "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public enum SubprocessStream: String, Sendable, Equatable {
    case stdout
    case stderr
}

public enum SubprocessOutputMode: Sendable {
    case separate
    case combined
    case discardStderr
}

public enum SubprocessInput: Sendable {
    case nullDevice
    case inherit
    case data(Data)

    fileprivate func attach(to process: Process) -> Pipe? {
        switch self {
        case .data:
            let pipe = Pipe()
            process.standardInput = pipe
            return pipe
        case .nullDevice:
            process.standardInput = FileHandle.nullDevice
            return nil
        case .inherit:
            return nil
        }
    }
}

public struct SubprocessDrainFailure: Error, Sendable {
    public let error: SubprocessDrainError
    public let output: SubprocessDrainResult
}

public enum SubprocessDrainError: Error, LocalizedError, Equatable {
    case launchFailed(String)
    case unreviewedSandboxBypass(sourceFile: String, sourceLine: UInt)
    case timedOut(seconds: TimeInterval, command: String)
    /// The folder it came from is no longer trusted.
    case lostTrust(command: String)
    case outputDrainTimedOut(command: String)
    case outputReadFailed(stream: SubprocessStream, command: String, message: String)

    public var errorDescription: String? {
        switch self {
        case .launchFailed(let message):
            return "Failed to launch subprocess: \(message)"
        case let .unreviewedSandboxBypass(sourceFile, sourceLine):
            return "Unreviewed sandbox bypass at \(sourceFile):\(sourceLine)"
        case .timedOut(let seconds, let command):
            return "Subprocess timed out after \(Int(seconds))s: \(command)"
        case .lostTrust(let command):
            return "Stopped because the folder is no longer trusted: \(command)"
        case .outputDrainTimedOut(let command):
            return "Subprocess exited before stdout/stderr closed: \(command)"
        case let .outputReadFailed(stream, command, message):
            return "Failed to read subprocess \(stream.rawValue) for \(command): \(message)"
        }
    }
}

public enum SubprocessDrain {
    typealias OutputReader = @Sendable (SubprocessStream, FileHandle) throws -> Data

    /// Retain bytes received before a launch, timeout, or drain failure.
    /// `onLaunch` gets the running child, for a caller that may want to end it early.
    public static func capture(
        executable: String,
        arguments: [String],
        currentDirectory: String?,
        environment: [String: String]?,
        timeout: TimeInterval?,
        standardInput: SubprocessInput = .nullDevice,
        outputMode: SubprocessOutputMode = .separate,
        onLaunch: (Process) -> Void = { _ in },
        fromProject folder: String? = nil,
        sourceFile: StaticString = #filePath,
        sourceLine: UInt = #line
    ) -> Result<SubprocessDrainResult, SubprocessDrainFailure> {
        let output = MutexBox(initialState: (stdout: Data(), stderr: Data()))
        do {
            return .success(try run(
                executable: executable, arguments: arguments,
                currentDirectory: currentDirectory, environment: environment,
                timeout: timeout, standardInput: standardInput,
                sourceFile: sourceFile, sourceLine: sourceLine,
                outputMode: outputMode, onLaunch: onLaunch, fromProject: folder,
                outputReader: { stream, handle in
                    while let chunk = try handle.read(upToCount: 16 * 1024), !chunk.isEmpty {
                        output.withLock { state in
                            if stream == .stdout { state.stdout.append(chunk) } else { state.stderr.append(chunk) }
                        }
                    }
                    return output.withLock { stream == .stdout ? $0.stdout : $0.stderr }
                }
            ))
        } catch {
            let captured = output.withLock { state in
                SubprocessDrainResult(
                    exitCode: -1,
                    stdoutData: state.stdout,
                    stderrData: state.stderr
                )
            }
            return .failure(SubprocessDrainFailure(
                error: error as? SubprocessDrainError ?? .launchFailed(error.localizedDescription),
                output: captured
            ))
        }
    }

    /// Nil directory and environment inherit the parent's values. Input bytes
    /// are written concurrently with both output readers so a full input pipe
    /// cannot prevent the parent from draining a child's output.
    /// `fromProject` names the folder whose own code runs, and ends the program
    /// when that folder is no longer trusted, after `timeToFinish`.
    public static func run(
        executable: String,
        arguments: [String],
        currentDirectory: String?,
        environment: [String: String]?,
        timeout: TimeInterval?,
        standardInput: SubprocessInput = .nullDevice,
        outputMode: SubprocessOutputMode = .separate,
        drainQueueLabel: String = "burin.subprocess.drain",
        fromProject folder: String? = nil,
        timeToFinish: TimeInterval = 0,
        sourceFile: StaticString = #filePath,
        sourceLine: UInt = #line
    ) throws -> SubprocessDrainResult {
        try run(
            executable: executable,
            arguments: arguments,
            currentDirectory: currentDirectory,
            environment: environment,
            timeout: timeout,
            standardInput: standardInput,
            drainQueueLabel: drainQueueLabel,
            sourceFile: sourceFile,
            sourceLine: sourceLine,
            outputMode: outputMode,
            fromProject: folder,
            timeToFinish: timeToFinish,
            outputReader: { _, handle in
                try handle.readToEnd() ?? Data()
            }
        )
    }

    // The internal overload deliberately mirrors the public process contract
    // and keeps the full launch, timeout, and drain lifecycle in one owner.
    // swiftlint:disable:next cyclomatic_complexity function_body_length function_parameter_count
    static func run(
        executable: String,
        arguments: [String],
        currentDirectory: String?,
        environment: [String: String]?,
        timeout: TimeInterval?,
        standardInput: SubprocessInput = .nullDevice,
        drainQueueLabel: String = "burin.subprocess.drain",
        sourceFile: StaticString = #filePath,
        sourceLine: UInt = #line,
        outputMode: SubprocessOutputMode = .separate,
        onLaunch: (Process) -> Void = { _ in },
        fromProject folder: String? = nil,
        timeToFinish: TimeInterval = 0,
        outputReader: @escaping OutputReader
    ) throws -> SubprocessDrainResult {
        // Check evaluated arguments before spawning, including assembled flags.
        // A different call in the same file has a different location and cannot
        // borrow another launch's reviewed exception.
        if arguments.prefix(while: { $0 != "--" }).contains("--no-sandbox"),
           !HarnSandboxExceptions.permits(sourceFile: sourceFile.description, sourceLine: sourceLine) {
            throw SubprocessDrainError.unreviewedSandboxBypass(
                sourceFile: sourceFile.description, sourceLine: sourceLine
            )
        }
        // A child may close stdin before or during the asynchronous write.
        // Ignore SIGPIPE at this process-owning boundary so FileHandle reports
        // EPIPE instead of terminating Burin or its XCTest host. The write
        // below intentionally treats that closed reader as a normal child
        // outcome; exit status and captured output remain authoritative.
        ProcessSignalSupport.ignoreSIGPIPE()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let environment { process.environment = environment }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let stdinPipe = standardInput.attach(to: process)
        process.standardOutput = stdoutPipe
        switch outputMode {
        case .separate: process.standardError = stderrPipe
        case .combined: process.standardError = stdoutPipe
        case .discardStderr: process.standardError = FileHandle.nullDevice
        }

        let stdoutBox = MutexBox<Data>(initialState: Data())
        let stderrBox = MutexBox<Data>(initialState: Data())
        let stdoutReadError = MutexBox<String?>(initialState: nil)
        let stderrReadError = MutexBox<String?>(initialState: nil)
        let drainGroup = DispatchGroup()
        // One serial queue per stream. Callers often block a Swift concurrency
        // thread here, and once every core's thread is blocked, work on a
        // concurrent queue gets no thread at all: the readers would never start
        // and the caller would wait on them. A serial queue always gets a thread.
        let streamQueue = { (stream: String) in DispatchQueue(label: "\(drainQueueLabel).\(stream)") }

        let drain = { (stream: SubprocessStream, pipe: Pipe, box: MutexBox<Data>, errorBox: MutexBox<String?>) in
            drainGroup.enter()
            streamQueue(stream.rawValue).async {
                defer { drainGroup.leave() }
                do {
                    let data = try outputReader(stream, pipe.fileHandleForReading)
                    box.withLock { $0 = data }
                } catch {
                    errorBox.withLock { $0 = error.localizedDescription }
                }
            }
        }
        drain(.stdout, stdoutPipe, stdoutBox, stdoutReadError)
        drain(.stderr, stderrPipe, stderrBox, stderrReadError)

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exitSemaphore.signal() }

        do {
            try ChildProcessLaunch.launch(process)
            onLaunch(process)
            closePipeForParentWrite(stdoutPipe)
            closePipeForParentWrite(stderrPipe)
            if let stdinPipe, case let .data(input) = standardInput {
                streamQueue("stdin").async {
                    // A child that exits before reading everything closes the
                    // pipe under us. That is a normal outcome, not an error to
                    // report: the exit code and output already describe it.
                    try? stdinPipe.fileHandleForWriting.write(contentsOf: input)
                    SubprocessDrain.closePipeForParentWrite(stdinPipe)
                }
            }
        } catch {
            closePipeForParentWrite(stdoutPipe)
            closePipeForParentWrite(stderrPipe)
            if let stdinPipe {
                closePipeForParentWrite(stdinPipe)
                closePipeForRead(stdinPipe)
            }
            closePipeForRead(stdoutPipe)
            closePipeForRead(stderrPipe)
            _ = drainGroup.wait(timeout: .now() + 1)
            throw SubprocessDrainError.launchFailed(error.localizedDescription)
        }

        let command = ([executable] + arguments).joined(separator: " ")
        let running = folder.map {
            RunningProjectPrograms.shared.add(from: $0, child: process.processIdentifier, timeToFinish: timeToFinish).id
        }
        defer { if let running { RunningProjectPrograms.shared.remove(running) } }
        if let timeout, exitSemaphore.wait(timeout: .now() + timeout) == .timedOut {
            stopTimedOutChild(process, exitSemaphore: exitSemaphore, drainGroup: drainGroup,
                              pipes: [stdoutPipe, stderrPipe])
            throw SubprocessDrainError.timedOut(
                seconds: timeout,
                command: command
            )
        }
        if timeout == nil { exitSemaphore.wait() }
        if let running, !RunningProjectPrograms.shared.remove(running) {
            if drainGroup.wait(timeout: .now() + 1) == .timedOut {
                closePipeForRead(stdoutPipe)
                closePipeForRead(stderrPipe)
            }
            throw SubprocessDrainError.lostTrust(command: command)
        }
        if drainGroup.wait(timeout: .now() + 1) == .timedOut {
            closePipeForRead(stdoutPipe)
            closePipeForRead(stderrPipe)
            _ = drainGroup.wait(timeout: .now() + 1)
            throw SubprocessDrainError.outputDrainTimedOut(command: command)
        }
        if let message = stdoutReadError.withLock({ $0 }) {
            throw SubprocessDrainError.outputReadFailed(
                stream: .stdout,
                command: command,
                message: message
            )
        }
        if let message = stderrReadError.withLock({ $0 }) {
            throw SubprocessDrainError.outputReadFailed(
                stream: .stderr,
                command: command,
                message: message
            )
        }

        return SubprocessDrainResult(
            exitCode: process.terminationStatus,
            stdoutData: stdoutBox.withLock { $0 },
            stderrData: stderrBox.withLock { $0 },
            terminationReason: process.terminationReason
        )
    }

    /// TERM, then KILL after a second. The killed child's write ends close, so the
    /// readers reach EOF with everything it wrote; closing first can drop the last
    /// chunk on Linux. Only a grandchild still holding a pipe needs the forced close.
    private static func stopTimedOutChild(
        _ process: Process, exitSemaphore: DispatchSemaphore, drainGroup: DispatchGroup, pipes: [Pipe]
    ) {
        #if canImport(Darwin) || canImport(Glibc)
        let pid = process.processIdentifier
        #endif
        #if canImport(Darwin)
        // First, because they cannot be found any more once the child is gone.
        StartedPrograms.Program(pid).map(StartedPrograms.end(startedBy:))
        #endif
        process.terminate()
        if exitSemaphore.wait(timeout: .now() + 1) == .timedOut {
            #if canImport(Darwin) || canImport(Glibc)
            sendSignal(SIGKILL, to: pid)
            _ = exitSemaphore.wait(timeout: .now() + 1)
            #endif
        }
        if drainGroup.wait(timeout: .now() + 1) == .timedOut {
            pipes.forEach(closePipeForRead)
            _ = drainGroup.wait(timeout: .now() + 1)
        }
    }

    private static func closePipeForRead(_ pipe: Pipe) {
        do {
            try pipe.fileHandleForReading.close()
        } catch {
            pipe.fileHandleForReading.closeFile()
        }
    }

    private static func closePipeForParentWrite(_ pipe: Pipe) {
        do {
            try pipe.fileHandleForWriting.close()
        } catch {
            pipe.fileHandleForWriting.closeFile()
        }
    }

    private static func sendSignal(_ signal: Int32, to pid: Int32) {
        #if canImport(Darwin)
        _ = Darwin.kill(pid, signal)
        #elseif canImport(Glibc)
        _ = Glibc.kill(pid, signal)
        #else
        _ = (signal, pid)
        #endif
    }
}
