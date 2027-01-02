//
//  ACPStdioClient.swift
//  BurinCore
//
//  One newline-delimited JSON-RPC client over a child process's stdio, used for
//  `harn serve acp` and `harn mcp-serve`. Event-driven (no polling): stdout is
//  framed by `ACPNDJSONFramer`, responses resume the awaiting request by id,
//  and a child exit or per-request timeout fails the request with the child's
//  redacted stderr.
//

import Foundation
import LSPClient

public enum ACPStdioClientError: Error, Equatable {
    case launchFailed(String)
    /// The child is gone; `summary` carries its exit status and redacted stderr.
    case processExited(summary: String)
    case writeFailed(String)
    /// `diagnostic` is the child's redacted stderr so far.
    case timedOut(method: String, diagnostic: String)
    case rpcError(message: String)
}

public final class ACPStdioClient: @unchecked Sendable {
    private let label: String
    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let queue = DispatchQueue(label: "com.burin.acp-stdio-client")
    private var framer = ACPNDJSONFramer()
    /// Bytes read off the pipes but not yet consumed. Guarded by `ioLock`, not `queue`, so
    /// the exit path sees everything a readability handler already took from a pipe.
    private let ioLock = NSLock()
    private var stdoutInbox = Data()
    private var stderrBuffer = Data()
    private var pending: [Int: CheckedContinuation<ACPValue, Error>] = [:]
    private var nextRequestID = 1
    private var hasExited = false

    /// Launches the child immediately. `label` names the client in exit summaries.
    public init(
        label: String,
        executable: String,
        arguments: [String],
        currentDirectory: String,
        environment: [String: String]
    ) throws {
        self.label = label
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: currentDirectory)
        process.environment = environment
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        installHandlers()
        // It may stop reading before the last write.
        ProcessSignalSupport.ignoreSIGPIPE()
        do {
            try ChildProcessLaunch.launch(process)
        } catch {
            close()
            throw ACPStdioClientError.launchFailed(error.localizedDescription)
        }
    }

    /// Separate from `init` so the handlers capture a fully initialized `self`.
    private func installHandlers() {
        process.terminationHandler = { [weak self] _ in
            guard let self else { return }
            queue.async { self.handleExit() }
        }
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            ioLock.lock()
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                stdoutInbox.append(data)
            }
            ioLock.unlock()
            if !data.isEmpty {
                queue.async { self.pumpStdout() }
            }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            ioLock.lock()
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                stderrBuffer.append(data)
            }
            ioLock.unlock()
        }
    }

    deinit {
        close()
    }

    public var isRunning: Bool { process.isRunning }

    public func close() {
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        if process.isRunning {
            process.terminate()
        }
    }

    public func sendRequest(
        method: String,
        params: ACPValue,
        timeoutSeconds: TimeInterval
    ) async throws -> ACPValue {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                self.enqueue(method: method, params: params, timeoutSeconds: timeoutSeconds, continuation: continuation)
            }
        }
    }

    // MARK: - Queue-confined state

    private func enqueue(
        method: String,
        params: ACPValue,
        timeoutSeconds: TimeInterval,
        continuation: CheckedContinuation<ACPValue, Error>
    ) {
        guard !hasExited, process.isRunning else {
            continuation.resume(throwing: ACPStdioClientError.processExited(summary: exitSummary()))
            return
        }
        let id = nextRequestID
        nextRequestID += 1
        do {
            try write(ACPRequest(id: id, method: method, params: params))
        } catch {
            continuation.resume(throwing: ACPStdioClientError.writeFailed(error.localizedDescription))
            return
        }
        pending[id] = continuation
        queue.asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
            guard let self, let timedOut = self.pending.removeValue(forKey: id) else { return }
            timedOut.resume(throwing: ACPStdioClientError.timedOut(method: method, diagnostic: self.redactedStderr()))
        }
    }

    private func write(_ message: some Encodable) throws {
        var data = try JSONEncoder().encode(message)
        data.append(UInt8(ascii: "\n"))
        try stdinPipe.fileHandleForWriting.write(contentsOf: data)
    }

    private func pumpStdout() {
        ioLock.lock()
        let data = stdoutInbox
        stdoutInbox = Data()
        ioLock.unlock()
        if !data.isEmpty {
            handleStdout(data)
        }
    }

    private func handleStdout(_ data: Data) {
        for message in framer.append(data) {
            switch message {
            case .response(let response):
                guard case .int(let id) = response.id,
                      let continuation = pending.removeValue(forKey: id) else { continue }
                if let error = response.error {
                    continuation.resume(throwing: ACPStdioClientError.rpcError(message: error.message))
                } else {
                    continuation.resume(returning: response.result ?? .null)
                }
            case .request(let request):
                // This client only issues requests; answer the child's so it does not wait on us.
                try? write(ACPResponse.error(
                    id: request.id,
                    code: ACPError.methodNotFound,
                    message: "Method not supported by the \(label)."
                ))
            case .notification:
                break
            }
        }
    }

    private func handleExit() {
        hasExited = true
        // The exit notification can beat the readability handlers: take what the child
        // wrote before it died so its last response and stderr are not lost.
        ioLock.lock()
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        stdoutInbox.append(Self.drain(stdoutPipe.fileHandleForReading))
        stderrBuffer.append(Self.drain(stderrPipe.fileHandleForReading))
        ioLock.unlock()
        pumpStdout()
        let error = ACPStdioClientError.processExited(summary: exitSummary())
        let waiting = pending
        pending.removeAll()
        for continuation in waiting.values {
            continuation.resume(throwing: error)
        }
    }

    /// Reads whatever is already buffered in the pipe, stopping at EOF or when nothing is
    /// ready, so a grandchild that still holds the write end open cannot block the exit path.
    private static func drain(_ handle: FileHandle) -> Data {
        let fd = handle.fileDescriptor
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 0) > 0, descriptor.revents & Int16(POLLIN) != 0 else {
                return data
            }
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                data.append(buffer, count: count)
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                return data
            }
        }
    }

    private func redactedStderr() -> String {
        ioLock.lock()
        let captured = stderrBuffer
        ioLock.unlock()
        let text = String(data: captured, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return CredentialSecretValueRedactor.redactValues(in: text)
    }

    private func exitSummary() -> String {
        let stderr = redactedStderr()
        guard !process.isRunning else {
            return stderr.isEmpty ? "\(label) is not running." : stderr
        }
        let reason: String
        switch process.terminationReason {
        case .exit: reason = "\(label) exited with code \(process.terminationStatus)."
        case .uncaughtSignal: reason = "\(label) terminated with signal \(process.terminationStatus)."
        @unknown default: reason = "\(label) terminated unexpectedly."
        }
        return stderr.isEmpty ? reason : "\(reason) \(stderr)"
    }
}
