//
//  DaemonClient.swift
//  BurinCore
//
//  Client for communicating with a running workspace daemon.
//  All frontend traffic goes through the shared workspace capability RPC.
//

import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private let daemonClientLogger = BurinLogger(subsystem: "com.burin.code", category: "DaemonClient")

public class DaemonClient {

    public let paths: DaemonPaths

    public init(projectRoot: String) {
        self.paths = DaemonPaths(projectRoot: projectRoot)
    }

    /// Check if a daemon is running for this project.
    public var isAvailable: Bool {
        paths.isRunning()
    }

    /// Read the daemon state (PID, languages, etc.).
    public var state: DaemonState? {
        paths.readState()
    }

    // MARK: - Send request

    /// Send a request to the daemon and return the response.
    /// Returns nil only when the socket-level transport is unavailable.
    /// Read timeouts and application-level protocol errors are returned in
    /// `DaemonResponse.error` so repair logic can make a distinction.
    public func send(method: String, params: [String: ACPValue] = [:]) -> DaemonResponse? {
        guard paths.isRunning() else {
            daemonClientLogger.debug("daemon transport unavailable: isRunning=false method=\(method)")
            return nil
        }

        guard let fd = DaemonSocket.openUnixClientSocket(path: paths.socketPath) else {
            daemonClientLogger.warning(
                "daemon transport unavailable: connect-failed method=\(method) errno=\(errno) detail=\(String(cString: strerror(errno)))"
            )
            return nil
        }
        defer { close(fd) }

        let request = DaemonRequest(
            id: UUID().uuidString,
            method: method,
            params: params.isEmpty ? nil : params
        )
        guard let requestData = try? JSONEncoder().encode(request) else { return nil }

        let baseTimeout = readTimeoutSeconds(for: method)

        switch DaemonSocket.writeLine(fd: fd, payload: requestData) {
        case .success:
            break
        case .shortWrite(let written, let expected):
            daemonClientLogger.warning(
                "daemon transport unavailable: short-write method=\(method) written=\(written) expected=\(expected)"
            )
            return nil
        case .error(let errnoValue, let detail):
            daemonClientLogger.warning(
                "daemon transport unavailable: write-failed method=\(method) errno=\(errnoValue) detail=\(detail)"
            )
            return nil
        }

        return readResponseWithRetry(
            fd: fd,
            method: method,
            requestId: request.id,
            baseTimeout: baseTimeout
        )
    }

    private func readResponseWithRetry(
        fd: Int32,
        method: String,
        requestId: String,
        baseTimeout: Int
    ) -> DaemonResponse? {
        var readTimeout = baseTimeout
        for attempt in 0..<2 {
            DaemonSocket.setReadTimeout(fd: fd, seconds: readTimeout)
            let outcome = classifyReadOutcome(
                result: DaemonSocket.readLine(fd: fd),
                method: method,
                requestId: requestId,
                readTimeout: readTimeout,
                attempt: attempt
            )
            switch outcome {
            case .response(let response):
                return response
            case .retry(let nextTimeout):
                readTimeout = nextTimeout
                continue
            case .fail:
                return nil
            }
        }
        return DaemonResponse(
            id: requestId,
            error: "daemon response timed out after \(readTimeout)s"
        )
    }

    private enum ReadResult {
        case response(DaemonResponse?)
        case retry(Int)
        case fail
    }

    private func classifyReadOutcome(
        result: DaemonSocket.ReadOutcome,
        method: String,
        requestId: String,
        readTimeout: Int,
        attempt: Int
    ) -> ReadResult {
        switch result {
        case .line(let body):
            guard !body.isEmpty else {
                daemonClientLogger.warning("daemon response decode failed: empty-body method=\(method)")
                return .fail
            }
            guard let response = try? JSONDecoder().decode(DaemonResponse.self, from: body) else {
                daemonClientLogger.warning("daemon response decode failed: invalid-json method=\(method)")
                return .fail
            }
            return .response(response)
        case .empty:
            daemonClientLogger.warning(
                "daemon transport unavailable: empty-read/EOF method=\(method) total_bytes=0"
            )
            return .fail
        case .eof(let partial):
            daemonClientLogger.warning(
                "daemon transport unavailable: eof-after-partial method=\(method) total_bytes=\(partial.count)"
            )
            return .fail
        case .error(let errnoValue, let detail):
            if shouldRetryReadTimeout(errno: errnoValue, method: method) && attempt == 0 {
                let nextTimeout = readTimeout * 2
                daemonClientLogger.warning(
                    "daemon transport timed out, retrying method=\(method) " +
                    "attempt=1/2 timeout=\(nextTimeout)s"
                )
                return .retry(nextTimeout)
            }
            if isReadTimeout(errno: errnoValue) {
                daemonClientLogger.warning(
                    "daemon response timed out after \(readTimeout)s method=\(method) "
                        + "errno=\(errnoValue) detail=\(detail)"
                )
                return .response(
                    DaemonResponse(
                        id: requestId,
                        error: "daemon response timed out after \(readTimeout)s"
                    )
                )
            }
            daemonClientLogger.warning(
                "daemon transport unavailable: read-failed method=\(method) "
                + "errno=\(errnoValue) detail=\(detail)"
            )
            return .fail
        case .oversized(let bytesRead):
            daemonClientLogger.warning(
                "daemon response exceeded framing budget method=\(method) bytes=\(bytesRead)"
            )
            return .fail
        }
    }

    private func readTimeoutSeconds(for method: String) -> Int {
        // Ping used to be 1s; under CPU contention (daemon mid-scan or pyright
        // spawn) a healthy daemon would miss the window and trip a false
        // "daemon dead" verdict that cascaded into a restart storm. 3s is
        // still tight but no longer noise-sensitive.
        if method == DaemonMethod.ping {
            return 3
        }
        if method == DaemonMethod.ready {
            return 20
        }
        if method == DaemonMethod.workspaceCall || method == DaemonMethod.fileChanged {
            return 20
        }
        return 5
    }

    private func shouldRetryReadTimeout(errno: Int32, method: String) -> Bool {
        guard isReadTimeout(errno: errno) else { return false }
        return method == DaemonMethod.workspaceCall || method == DaemonMethod.fileChanged || method == DaemonMethod.ready
    }

    private func isReadTimeout(errno: Int32) -> Bool {
        errno == EAGAIN || errno == EWOULDBLOCK
    }

    // MARK: - Convenience methods

    public func ping() -> Bool {
        guard let response = send(method: DaemonMethod.ping) else { return false }
        return response.error == nil
    }

    public func shutdown() -> Bool {
        guard let response = send(method: DaemonMethod.shutdown) else { return false }
        return response.error == nil
    }

    public func notifyFileChanged(path: String) -> DaemonResponse? {
        send(method: DaemonMethod.fileChanged, params: ["path": .string(path)])
    }

    public func workspaceCall(
        capability: String,
        op: String,
        params: [String: ACPValue] = [:]
    ) -> DaemonResponse? {
        send(
            method: DaemonMethod.workspaceCall,
            params: [
                "capability": .string(capability),
                "op": .string(op),
                "params": .object(params)
            ]
        )
    }

    public func status() -> DaemonResponse? {
        send(method: DaemonMethod.status)
    }
}
