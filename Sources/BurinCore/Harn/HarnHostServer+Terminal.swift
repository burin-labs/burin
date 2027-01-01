//
//  HarnHostServer+Terminal.swift
//  BurinCore
//
//  ACP terminal methods extracted from HarnHostServer to keep the
//  main class body under the SwiftLint type_body_length limit.
//

import Foundation
import LSPClient

private final class TerminalOutputBuffer: Sendable {
    private let storage = MutexBox(initialState: Data())

    init(pipe: Pipe?, group: DispatchGroup) {
        guard let pipe else { return }
        group.enter()
        DispatchQueue.global().async {
            defer { group.leave() }
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            self.storage.withLock { $0 = output }
        }
    }

    var data: Data { storage.withLock { $0 } }
}

extension HarnHostServer {

    // MARK: - ACP Terminal Methods

    /// Active terminal processes keyed by terminal ID.
    /// Access must be on the main queue or serialized externally (all callers are
    /// already dispatched sequentially from the JSON-RPC request handler).
    nonisolated(unsafe) static var terminals: [String: Process] = [:]
    static let terminalsLock = NSLock()

    func handleTerminalCreate(params: ACPValue?) -> ACPValue {
        guard let obj = params?.objectValue,
              let command = obj["command"]?.stringValue else {
            return .object(["error": .string("missing command")])
        }
        let args = obj["args"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let rawCwd = obj["cwd"]?.stringValue ?? environment.projectRoot
        let cwd = HarnHostServer.resolvePath(rawCwd, root: environment.projectRoot)
        if let error = environment.toolExecutor?.validatePathInProject(cwd) {
            return .object(["error": .string(error), "is_error": .bool(true)])
        }

        let proc = Process()
        if args.isEmpty {
            // No discrete argv: the caller passed a single command line meant
            // for the shell (mirrors process.exec "shell" mode).
            let invocation = ShellPathResolver.invocation(for: command)
            proc.executableURL = URL(fileURLWithPath: invocation.executablePath)
            proc.arguments = invocation.arguments
        } else {
            // argv mode: run `command` directly with `args` as the argument
            // vector. No shell is involved, so metacharacters (`; | $() \``) in
            // any `args` element are passed as literal arguments and cannot
            // launch a second command. Mirrors process.exec "argv" mode.
            let executablePath = ExecutableResolver.resolve(command) ?? command
            proc.executableURL = URL(fileURLWithPath: executablePath)
            proc.arguments = args
        }
        proc.currentDirectoryURL = URL(fileURLWithPath: cwd)

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            let launched: String? = try startedTerminals.withLock { terminals in
                guard terminals != nil, HostRequest.refusal == nil else { return nil }
                try ChildProcessLaunch.launch(proc)
                ProcessSignalSupport.isolateInOwnProcessGroup(pid: proc.processIdentifier)
                let termId = "term-\(proc.processIdentifier)"
                terminals?[termId] = proc
                return termId
            }
            guard let termId = launched else {
                return .object(["error": .string(HostRequest.stopped), "is_error": .bool(true)])
            }
            Self.terminalsLock.lock()
            Self.terminals[termId] = proc
            Self.terminalsLock.unlock()
            return .object(["terminalId": .string(termId), "pid": .int(Int(proc.processIdentifier))])
        } catch {
            return .object(["error": .string(error.localizedDescription)])
        }
    }

    /// Ends the commands this reply started here, at once, and starts no more.
    public func endTerminals() {
        let started = startedTerminals.withLock { terminals in
            defer { terminals = nil }
            return terminals ?? [:]
        }
        started.values.forEach(StartedPrograms.end)
    }

    func handleTerminalWaitForExit(params: ACPValue?) async -> ACPValue {
        guard let termId = params?.objectValue?["terminalId"]?.stringValue else {
            return .object(["exitCode": .int(-1)])
        }
        let timeout = params?.objectValue?["timeout"]?.intValue ?? 60
        let proc = Self.terminalsLock.withLock { Self.terminals[termId] }
        guard let proc else {
            return .object(["exitCode": .int(-1)])
        }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                // Drain stdout/stderr concurrently with the wait. Reading only
                // after the process exits deadlocks any child that writes more
                // than the pipe buffer (~64KB): it blocks on a full pipe, never
                // exits, and we wait the full timeout for nothing.
                let drainGroup = DispatchGroup()
                let outBuffer = TerminalOutputBuffer(pipe: proc.standardOutput as? Pipe, group: drainGroup)
                let errBuffer = TerminalOutputBuffer(pipe: proc.standardError as? Pipe, group: drainGroup)

                let deadline = DispatchTime.now() + .seconds(timeout)
                let semaphore = DispatchSemaphore(value: 0)
                DispatchQueue.global().async {
                    proc.waitUntilExit()
                    semaphore.signal()
                }
                let timedOut = semaphore.wait(timeout: deadline) == .timedOut && proc.isRunning
                if timedOut {
                    // Signal the whole process group so a descendant holding the
                    // pipe write end open can't keep the drain blocked.
                    let pid = proc.processIdentifier
                    if pid > 0 { kill(-pid, SIGTERM) }
                    proc.terminate()
                    Thread.sleep(forTimeInterval: 0.5)
                    if proc.isRunning, pid > 0 {
                        kill(-pid, SIGKILL)
                        kill(pid, SIGKILL)
                    }
                }
                let exitCode = timedOut ? -1 : Int(proc.terminationStatus)
                // The process has exited (or been killed), closing the pipe
                // write ends, so the concurrent drains hit EOF and finish.
                drainGroup.wait()
                let stdout = String(data: outBuffer.data, encoding: .utf8) ?? ""
                let stderr = String(data: errBuffer.data, encoding: .utf8) ?? ""
                Self.terminalsLock.lock()
                Self.terminals.removeValue(forKey: termId)
                Self.terminalsLock.unlock()
                let combined: String
                if timedOut {
                    combined = "Command timed out after \(timeout)s"
                } else {
                    combined = stdout + (stderr.isEmpty ? "" : (stdout.isEmpty ? stderr : "\n" + stderr))
                }
                continuation.resume(returning: .object([
                    "exitCode": .int(exitCode),
                    "stdout": .string(stdout),
                    "stderr": .string(stderr),
                    "timedOut": .bool(timedOut),
                    "combined": .string(combined)
                ]))
            }
        }
    }

    func handleTerminalKill(params: ACPValue?) -> ACPValue {
        guard let termId = params?.objectValue?["terminalId"]?.stringValue else {
            return .null
        }
        Self.terminalsLock.lock()
        let proc = Self.terminals.removeValue(forKey: termId)
        Self.terminalsLock.unlock()
        proc?.terminate()
        return .null
    }

    func handleTerminalOutput(params: ACPValue?) -> ACPValue {
        guard let termId = params?.objectValue?["terminalId"]?.stringValue else {
            return .object(["output": .string("")])
        }
        Self.terminalsLock.lock()
        let proc = Self.terminals[termId]
        Self.terminalsLock.unlock()
        guard let proc, let outPipe = proc.standardOutput as? Pipe else {
            return .object(["output": .string("")])
        }
        let data = outPipe.fileHandleForReading.availableData
        let output = String(data: data, encoding: .utf8) ?? ""
        return .object(["output": .string(output)])
    }

    func handleTerminalRelease(params: ACPValue?) -> ACPValue {
        guard let termId = params?.objectValue?["terminalId"]?.stringValue else {
            return .null
        }
        Self.terminalsLock.lock()
        Self.terminals.removeValue(forKey: termId)
        Self.terminalsLock.unlock()
        return .null
    }
}
