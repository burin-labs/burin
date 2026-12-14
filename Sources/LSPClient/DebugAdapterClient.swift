//
//  DebugAdapterClient.swift
//  LSPClient
//
//  Debug Adapter Protocol (DAP) client over stdio.
//

import Foundation

// MARK: - DAP Types

public struct DAPStoppedEvent: Sendable {
    public let reason: String
    public let threadId: Int
    public let description: String?
    public let text: String?
    public let allThreadsStopped: Bool?
    public let preserveFocusHint: Bool?
}

public struct DAPOutputEvent: Sendable {
    public let category: String?
    public let output: String
    public let source: DAPSource?
    public let line: Int?
}

public struct DAPBreakpointEvent: Sendable {
    public let reason: String
    public let breakpoint: DAPBreakpoint
}

public struct DAPThreadEvent: Sendable {
    public let reason: String
    public let threadId: Int?
}

public struct DAPContinuedEvent: Sendable {
    public let threadId: Int?
    public let allThreadsContinued: Bool?
}

public struct DAPSource: Sendable {
    public let name: String?
    public let path: String?

    public init(name: String?, path: String?) {
        self.name = name
        self.path = path
    }
}

public struct DAPBreakpoint: Sendable {
    public let id: Int?
    public let verified: Bool
    public let line: Int?
    public let message: String?
}

public struct DAPStackFrame: Sendable {
    public let id: Int
    public let name: String
    public let source: DAPSource?
    public let line: Int
    public let column: Int

    public init(
        id: Int,
        name: String,
        source: DAPSource?,
        line: Int,
        column: Int
    ) {
        self.id = id
        self.name = name
        self.source = source
        self.line = line
        self.column = column
    }
}

public struct DAPScope: Sendable {
    public let name: String
    public let variablesReference: Int
    public let expensive: Bool
}

public struct DAPVariable: Sendable {
    public let name: String
    public let value: String
    public let type: String?
    public let variablesReference: Int

    public init(
        name: String,
        value: String,
        type: String?,
        variablesReference: Int
    ) {
        self.name = name
        self.value = value
        self.type = type
        self.variablesReference = variablesReference
    }
}

public struct DAPThread: Sendable, Equatable {
    public let id: Int
    public let name: String
    public let parentId: Int?
    public let status: String?
    public let suspendReason: String?

    public init(
        id: Int,
        name: String,
        parentId: Int? = nil,
        status: String? = nil,
        suspendReason: String? = nil
    ) {
        self.id = id
        self.name = name
        self.parentId = parentId
        self.status = status
        self.suspendReason = suspendReason
    }
}

// MARK: - Configuration

public struct DebugAdapterConfig: Sendable {
    public let adapterPath: String
    public let adapterArgs: [String]
    public let type: String
    public let extraEnvironment: [String: String]

    public init(
        adapterPath: String,
        adapterArgs: [String],
        type: String,
        extraEnvironment: [String: String] = [:]
    ) {
        self.adapterPath = adapterPath
        self.adapterArgs = adapterArgs
        self.type = type
        self.extraEnvironment = extraEnvironment
    }
}

/// Configuration for the DAP initialize request.
public struct DAPInitializeConfig {
    public let adapterID: String
    public let clientName: String
    public let linesStartAt1: Bool
    public let columnsStartAt1: Bool
    public let supportsVariableType: Bool
    public let supportsVariablePaging: Bool

    public init(adapterID: String, clientName: String, linesStartAt1: Bool = true,
                columnsStartAt1: Bool = true, supportsVariableType: Bool = true,
                supportsVariablePaging: Bool = false) {
        self.adapterID = adapterID
        self.clientName = clientName
        self.linesStartAt1 = linesStartAt1
        self.columnsStartAt1 = columnsStartAt1
        self.supportsVariableType = supportsVariableType
        self.supportsVariablePaging = supportsVariablePaging
    }
}

/// Outcome of handling a DAP reverse request (server-initiated request).
/// `.success` body is sent verbatim as the DAP response `body`. `.failure`
/// becomes `success: false` with `message` populated, matching the DAP
/// best-practice for unknown / failed reverse-request commands
/// (`runInTerminal`-style error responses).
///
/// Marked `@unchecked Sendable` because the body dict carries `Any`
/// values (JSON-shaped) — same compromise the surrounding DAP code
/// already makes for `pendingRequests` continuations and `arguments`
/// dicts. The values are JSON-derived and therefore value-type-only in
/// practice; the unchecked annotation is a calculated risk consistent
/// with the rest of this client.
public enum ServerRequestResult: @unchecked Sendable {
    case success(body: [String: Any]?)
    case failure(message: String)
}

// MARK: - Errors

public enum DAPError: Error, LocalizedError {
    case serverError(String)
    case notRunning
    case timeout
    case invalidResponse(String)
    /// Structural problem in a DAP response body — e.g. a required
    /// field missing. Distinct from `invalidResponse` (which is for
    /// syntactic issues) so callers can surface a precise diagnostic.
    case protocolError(String)

    public var errorDescription: String? {
        switch self {
        case .serverError(let msg): return "DAP: \(msg)"
        case .notRunning: return "Debug adapter not running"
        case .timeout: return "DAP request timed out"
        case .invalidResponse(let msg): return "Invalid DAP response: \(msg)"
        case .protocolError(let msg): return "DAP protocol error: \(msg)"
        }
    }
}

/// Result payload for `evaluate`, `setVariable`, and `setExpression`.
/// `variablesReference` is non-zero when the value is a composite that
/// the IDE can expand.
public struct DAPEvaluateResult: Sendable {
    public let value: String
    public let type: String?
    public let variablesReference: Int

    public init(value: String, type: String?, variablesReference: Int) {
        self.value = value
        self.type = type
        self.variablesReference = variablesReference
    }
}

// MARK: - Debug Adapter Client

public actor DebugAdapterClient {
    var process: Process?
    var stdin: FileHandle?
    var stdoutHandle: FileHandle?
    var buffer = Data()
    var nextSeq = 1
    var pendingRequests: [Int: CheckedContinuation<SendableJSON, Error>] = [:]
    var readTask: Task<Void, Never>?
    var stderrReadTask: Task<Void, Never>?

    var stoppedHandler: (@Sendable (DAPStoppedEvent) -> Void)?
    var outputHandler: (@Sendable (DAPOutputEvent) -> Void)?
    var terminatedHandler: (@Sendable () -> Void)?
    var exitedHandler: (@Sendable (Int) -> Void)?
    var initializedHandler: (@Sendable () -> Void)?
    var breakpointHandler: (@Sendable (DAPBreakpointEvent) -> Void)?
    var threadHandler: (@Sendable (DAPThreadEvent) -> Void)?
    var continuedHandler: (@Sendable (DAPContinuedEvent) -> Void)?
    /// Optional handler called when 2+ consecutive heartbeat pings fail
    /// (the adapter is presumed wedged). Surfaces in UI as "Debug
    /// adapter unresponsive" with an offer to terminate.
    var unresponsiveHandler: (@Sendable () -> Void)?
    var heartbeatTask: Task<Void, Never>?
    /// Handles server-initiated requests (DAP reverse requests). Called
    /// for every incoming `type: "request"` frame; the handler returns a
    /// `ServerRequestResult` which is encoded as a DAP response and sent
    /// back to the adapter. Unknown commands should return `.failure`.
    var serverRequestHandler:
        (@Sendable (_ command: String, _ arguments: SendableJSON?) async -> ServerRequestResult)?

    public init() {
        SubprocessIOProtection.ignoreBrokenPipeSignal()
    }

    // MARK: - Event handler setters

    public func setStoppedHandler(_ handler: @escaping @Sendable (DAPStoppedEvent) -> Void) { stoppedHandler = handler }
    public func setOutputHandler(_ handler: @escaping @Sendable (DAPOutputEvent) -> Void) { outputHandler = handler }
    public func setTerminatedHandler(_ handler: @escaping @Sendable () -> Void) { terminatedHandler = handler }
    public func setExitedHandler(_ handler: @escaping @Sendable (Int) -> Void) { exitedHandler = handler }
    public func setInitializedHandler(_ handler: @escaping @Sendable () -> Void) { initializedHandler = handler }
    public func setBreakpointHandler(_ handler: @escaping @Sendable (DAPBreakpointEvent) -> Void) { breakpointHandler = handler }
    public func setThreadHandler(_ handler: @escaping @Sendable (DAPThreadEvent) -> Void) { threadHandler = handler }
    public func setContinuedHandler(_ handler: @escaping @Sendable (DAPContinuedEvent) -> Void) { continuedHandler = handler }
    public func setUnresponsiveHandler(_ handler: @escaping @Sendable () -> Void) { unresponsiveHandler = handler }
    public func setServerRequestHandler(
        _ handler: @escaping @Sendable (_ command: String, _ arguments: SendableJSON?) async -> ServerRequestResult
    ) {
        serverRequestHandler = handler
    }

    // MARK: - Lifecycle

    public func start(config: DebugAdapterConfig, projectRoot: String) throws {
        let proc = Process()
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()

        proc.executableURL = URL(fileURLWithPath: config.adapterPath)
        proc.arguments = config.adapterArgs
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe
        proc.currentDirectoryURL = URL(fileURLWithPath: projectRoot)
        proc.environment = buildEnvironment(extras: config.extraEnvironment)

        try ChildProcessLaunch.launch(proc)

        self.process = proc
        self.stdin = stdinPipe.fileHandleForWriting
        self.stdoutHandle = stdoutPipe.fileHandleForReading

        let handle = stdoutPipe.fileHandleForReading
        readTask = Task { [weak self] in
            while !Task.isCancelled {
                let data = handle.availableData
                if data.isEmpty {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                    continue
                }
                await self?.handleData(data)
            }
        }

        // Drain stderr for the adapter's lifetime. Nothing consumes it, but a
        // chatty adapter that logs to stderr would otherwise fill the fixed OS
        // pipe buffer and block on write — wedging the thread that services our
        // requests. We discard the bytes (LSPClient has no logger in scope).
        stderrReadTask = drainTask(handle: stderrPipe.fileHandleForReading)

        // Start the heartbeat once the adapter is up. Pings every 15s;
        // if two consecutive pings fail to get a response inside their
        // 5s budget, the adapter is presumed wedged and we notify the
        // host. The adapter side handles `harnPing` essentially for free
        // (no VM work), so the only failure modes are: process died, or
        // the adapter is stuck in something that's not draining the
        // message channel (a real bug we want surfaced).
        startHeartbeat()
    }

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            var consecutiveFailures = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self else { return }
                guard await self.isRunning else { return }
                do {
                    try await self.sendHeartbeatPing()
                    consecutiveFailures = 0
                } catch {
                    consecutiveFailures += 1
                    if consecutiveFailures >= 2 {
                        await self.fireUnresponsive()
                        return
                    }
                }
            }
        }
    }

    private func fireUnresponsive() {
        unresponsiveHandler?()
    }

    /// Actor-isolated heartbeat ping. Keeps the `[String: Any]` response
    /// confined to the actor so the nonisolated heartbeat task never has the
    /// non-`Sendable` dict cross its boundary — it only observes success or a
    /// thrown error.
    private func sendHeartbeatPing() async throws {
        _ = try await sendRequest(command: "harnPing", arguments: [:])
    }

    private func buildEnvironment(extras: [String: String] = [:]) -> [String: String] {
        ProcessLaunchEnvironment.build(extras: extras)
    }

    /// Read-and-discard loop that keeps a child's stderr pipe from filling.
    /// `availableData` returns empty at EOF (the process exited), which ends
    /// the loop; teardown terminates the process to force that EOF.
    private func drainTask(handle: FileHandle) -> Task<Void, Never> {
        Task.detached {
            while !Task.isCancelled {
                let data = handle.availableData
                if data.isEmpty { break }
            }
        }
    }

    public func stop() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        readTask?.cancel()
        readTask = nil
        stderrReadTask?.cancel()
        stderrReadTask = nil
        if let proc = process, proc.isRunning { proc.terminate() }
        process = nil
        stdin = nil
        stdoutHandle = nil
        let pending = Array(pendingRequests.values)
        pendingRequests.removeAll()
        for continuation in pending {
            continuation.resume(throwing: DAPError.notRunning)
        }
    }

    public var isRunning: Bool { process?.isRunning == true }

    // MARK: - DAP Requests

    public func initialize(config initConfig: DAPInitializeConfig) async throws {
        let args: [String: Any] = [
            "clientID": "burin",
            "clientName": initConfig.clientName,
            "adapterID": initConfig.adapterID,
            "locale": "en-US",
            "linesStartAt1": initConfig.linesStartAt1,
            "columnsStartAt1": initConfig.columnsStartAt1,
            "pathFormat": "path",
            "supportsVariableType": initConfig.supportsVariableType,
            "supportsVariablePaging": initConfig.supportsVariablePaging,
            "supportsRunInTerminalRequest": false
        ]
        // The DAP `initialize` capabilities response is not consumed by callers;
        // discard it (matching `launch`) so a non-Sendable `[String: Any]` does
        // not cross the actor boundary back to the @MainActor caller.
        _ = try await sendRequest(command: "initialize", arguments: args)
    }

    public func launch(args: Any) async throws {
        guard let launchArgs = args as? [String: Any] else {
            throw DAPError.invalidResponse("Launch args must be a dictionary")
        }
        _ = try await sendRequest(command: "launch", arguments: launchArgs)
    }

    public func attach(args: [String: Any]) async throws {
        _ = try await sendRequest(command: "attach", arguments: args)
    }

    public func configurationDone() async throws {
        _ = try await sendRequest(command: "configurationDone", arguments: [:])
    }

    /// Full breakpoint descriptor with condition, hit count, and log
    /// message. Mirrors the DAP 1.58+ `SourceBreakpoint` schema that
    /// harn-dap now accepts (see burin-code #87/#88/#89).
    public struct DAPBreakpointSpec: Sendable {
        public let line: Int
        public let condition: String?
        public let hitCondition: String?
        public let logMessage: String?

        public init(
            line: Int,
            condition: String? = nil,
            hitCondition: String? = nil,
            logMessage: String? = nil
        ) {
            self.line = line
            self.condition = condition
            self.hitCondition = hitCondition
            self.logMessage = logMessage
        }
    }

    public func setBreakpoints(
        source: DAPSource,
        breakpoints specs: [DAPBreakpointSpec]
    ) async throws -> [DAPBreakpoint] {
        var sourceDict: [String: Any] = [:]
        if let name = source.name { sourceDict["name"] = name }
        if let path = source.path { sourceDict["path"] = path }

        var breakpointsArray: [[String: Any]] = []
        for spec in specs {
            var bp: [String: Any] = ["line": spec.line]
            if let condition = spec.condition, !condition.isEmpty {
                bp["condition"] = condition
            }
            if let hit = spec.hitCondition, !hit.isEmpty {
                bp["hitCondition"] = hit
            }
            if let log = spec.logMessage, !log.isEmpty {
                bp["logMessage"] = log
            }
            breakpointsArray.append(bp)
        }

        let response = try await sendRequest(command: "setBreakpoints", arguments: [
            "source": sourceDict, "breakpoints": breakpointsArray
        ])
        guard let body = response["body"] as? [String: Any],
              let bps = body["breakpoints"] as? [[String: Any]] else { return [] }

        return bps.map { bp in
            DAPBreakpoint(id: bp["id"] as? Int, verified: bp["verified"] as? Bool ?? false,
                          line: bp["line"] as? Int, message: bp["message"] as? String)
        }
    }

    /// Legacy adapter: existing callers that only track line+condition
    /// can keep working unchanged. New code should construct
    /// `DAPBreakpointSpec` directly so hit counts and log messages
    /// flow through.
    public func setBreakpoints(source: DAPSource, lines: [Int], conditions: [String?]) async throws -> [DAPBreakpoint] {
        let specs = zip(lines, conditions + Array(repeating: Optional<String>.none, count: max(0, lines.count - conditions.count)))
            .map { line, condition in DAPBreakpointSpec(line: line, condition: condition) }
        return try await setBreakpoints(source: source, breakpoints: Array(specs))
    }

    /// DAP `setExceptionBreakpoints` — toggle the set of exception filters
    /// the adapter should pause on. Burin's harn-dap adapter accepts the
    /// Harn-lifecycle filter ids (`break-on-suspend`, `break-on-resume`,
    /// `break-on-drain-decision`) introduced by harn#1868 (S-17) so the
    /// IDE can ask the debugger to stop at lifecycle boundaries the same
    /// way it stops on line breakpoints.
    ///
    /// `filters` is the full active filter set; passing an empty array
    /// clears every lifecycle breakpoint. Returns the per-filter
    /// `verified` flags the adapter reports back so the UI can pop the
    /// toggle if the adapter rejects an unknown filter.
    public func setExceptionBreakpoints(filters: [String]) async throws -> [DAPBreakpoint] {
        let response = try await sendRequest(
            command: "setExceptionBreakpoints",
            arguments: ["filters": filters]
        )
        guard let body = response["body"] as? [String: Any],
              let bps = body["breakpoints"] as? [[String: Any]] else { return [] }
        return bps.map { bp in
            DAPBreakpoint(
                id: bp["id"] as? Int,
                verified: bp["verified"] as? Bool ?? false,
                line: bp["line"] as? Int,
                message: bp["message"] as? String
            )
        }
    }

    public func continueExecution(threadId: Int) async throws {
        _ = try await sendRequest(command: "continue", arguments: ["threadId": threadId])
    }

    public func next(threadId: Int) async throws {
        _ = try await sendRequest(command: "next", arguments: ["threadId": threadId])
    }

    public func stepIn(threadId: Int) async throws {
        _ = try await sendRequest(command: "stepIn", arguments: ["threadId": threadId])
    }

    public func stepOut(threadId: Int) async throws {
        _ = try await sendRequest(command: "stepOut", arguments: ["threadId": threadId])
    }

    public func pause(threadId: Int) async throws {
        _ = try await sendRequest(command: "pause", arguments: ["threadId": threadId])
    }

    /// DAP `setVariable` — rebind a named local in the paused frame.
    /// `value` is a Harn expression (not a literal) so callers can
    /// bind computed values without a pre-parse. Returns the stored
    /// value formatted for the IDE's Locals pane.
    public func setVariable(
        variablesReference: Int,
        name: String,
        value: String
    ) async throws -> DAPEvaluateResult {
        let response = try await sendRequest(command: "setVariable", arguments: [
            "variablesReference": variablesReference,
            "name": name,
            "value": value
        ])
        return try parseEvaluateBody(response: response)
    }

    /// DAP `setExpression` — currently accepts only bare identifiers in
    /// the Harn adapter. Dotted / subscripted lvalues surface a
    /// diagnostic from the server.
    public func setExpression(expression: String, value: String) async throws -> DAPEvaluateResult {
        let response = try await sendRequest(command: "setExpression", arguments: [
            "expression": expression,
            "value": value
        ])
        return try parseEvaluateBody(response: response)
    }

    /// DAP `restartFrame` — rewind a specific frame to its entry state.
    /// Pipeline authors use this to replay a Harn function with
    /// edited prompts or locals. Side effects already performed by the
    /// restarted frame are not rolled back.
    public func restartFrame(frameId: Int) async throws {
        _ = try await sendRequest(command: "restartFrame", arguments: ["frameId": frameId])
    }

    /// Custom `burin/promptProvenance` request. Takes a render's
    /// `promptId` plus an output byte offset and returns the source
    /// template span that produced that byte. Powers the
    /// transcript → template navigation.
    public struct PromptSpan: Sendable {
        public let templateUri: String
        public let templateLine: Int
        public let templateCol: Int
        public let outputStart: Int
        public let outputEnd: Int
        public let kind: String
        public let boundValue: String?
    }

    public func promptProvenance(promptId: String, outputOffset: Int) async throws -> PromptSpan {
        let response = try await sendRequest(command: "burin/promptProvenance", arguments: [
            "promptId": promptId,
            "outputOffset": outputOffset
        ])
        guard let body = response["body"] as? [String: Any] else {
            throw DAPError.protocolError("promptProvenance: missing body")
        }
        return PromptSpan(
            templateUri: body["templateUri"] as? String ?? "",
            templateLine: body["templateLine"] as? Int ?? 0,
            templateCol: body["templateCol"] as? Int ?? 0,
            outputStart: body["outputStart"] as? Int ?? 0,
            outputEnd: body["outputEnd"] as? Int ?? 0,
            kind: body["kind"] as? String ?? "text",
            boundValue: body["boundValue"] as? String
        )
    }

    public struct PromptConsumer: Sendable {
        public let promptId: String
        public let templateLine: Int
        public let templateCol: Int
        public let outputStart: Int
        public let outputEnd: Int
        public let kind: String
    }

    public func promptConsumers(
        templateUri: String,
        templateLineStart: Int = 1,
        templateLineEnd: Int = Int.max
    ) async throws -> [PromptConsumer] {
        let response = try await sendRequest(command: "burin/promptConsumers", arguments: [
            "templateUri": templateUri,
            "templateLineStart": templateLineStart,
            "templateLineEnd": templateLineEnd
        ])
        guard let body = response["body"] as? [String: Any],
              let rows = body["consumers"] as? [[String: Any]] else {
            return []
        }
        return rows.map { row in
            PromptConsumer(
                promptId: row["promptId"] as? String ?? "",
                templateLine: row["templateLine"] as? Int ?? 0,
                templateCol: row["templateCol"] as? Int ?? 0,
                outputStart: row["outputStart"] as? Int ?? 0,
                outputEnd: row["outputEnd"] as? Int ?? 0,
                kind: row["kind"] as? String ?? "text"
            )
        }
    }

    private func parseEvaluateBody(response: [String: Any]) throws -> DAPEvaluateResult {
        guard let body = response["body"] as? [String: Any] else {
            throw DAPError.protocolError("setVariable/setExpression: missing body")
        }
        return DAPEvaluateResult(
            value: (body["value"] as? String) ?? (body["result"] as? String) ?? "",
            type: body["type"] as? String,
            variablesReference: body["variablesReference"] as? Int ?? 0
        )
    }

    public func threads() async throws -> [DAPThread] {
        let response = try await sendRequest(command: "threads", arguments: [:])
        guard let body = response["body"] as? [String: Any],
              let threadsArray = body["threads"] as? [[String: Any]] else { return [] }
        return Self.parseThreads(threadsArray)
    }

    static func parseThreads(_ threadsArray: [[String: Any]]) -> [DAPThread] {
        threadsArray.compactMap { t in
            guard let id = t["id"] as? Int, let name = t["name"] as? String else { return nil }
            return DAPThread(
                id: id,
                name: name,
                parentId: t["parentId"] as? Int,
                status: t["status"] as? String,
                suspendReason: t["suspendReason"] as? String
            )
        }
    }

    public func stackTrace(threadId: Int) async throws -> [DAPStackFrame] {
        let response = try await sendRequest(command: "stackTrace", arguments: [
            "threadId": threadId, "startFrame": 0, "levels": 100
        ])
        guard let body = response["body"] as? [String: Any],
              let frames = body["stackFrames"] as? [[String: Any]] else { return [] }

        return frames.compactMap { f in
            guard let id = f["id"] as? Int, let name = f["name"] as? String,
                  let line = f["line"] as? Int, let column = f["column"] as? Int else { return nil }
            var source: DAPSource?
            if let s = f["source"] as? [String: Any] {
                source = DAPSource(name: s["name"] as? String, path: s["path"] as? String)
            }
            return DAPStackFrame(id: id, name: name, source: source, line: line, column: column)
        }
    }

    public func scopes(frameId: Int) async throws -> [DAPScope] {
        let response = try await sendRequest(command: "scopes", arguments: ["frameId": frameId])
        guard let body = response["body"] as? [String: Any],
              let scopesArray = body["scopes"] as? [[String: Any]] else { return [] }
        return scopesArray.compactMap { s in
            guard let name = s["name"] as? String, let ref = s["variablesReference"] as? Int else { return nil }
            return DAPScope(name: name, variablesReference: ref, expensive: s["expensive"] as? Bool ?? false)
        }
    }

    public func variables(reference: Int) async throws -> [DAPVariable] {
        let response = try await sendRequest(command: "variables", arguments: ["variablesReference": reference])
        guard let body = response["body"] as? [String: Any],
              let vars = body["variables"] as? [[String: Any]] else { return [] }
        return vars.compactMap { v in
            guard let name = v["name"] as? String, let value = v["value"] as? String else { return nil }
            return DAPVariable(name: name, value: value, type: v["type"] as? String,
                               variablesReference: v["variablesReference"] as? Int ?? 0)
        }
    }

    public func evaluate(expression: String, frameId: Int?, context: String) async throws -> String {
        var args: [String: Any] = ["expression": expression, "context": context]
        if let fid = frameId { args["frameId"] = fid }
        let response = try await sendRequest(command: "evaluate", arguments: args)
        guard let body = response["body"] as? [String: Any],
              let result = body["result"] as? String else {
            throw DAPError.invalidResponse("No result in evaluate response")
        }
        return result
    }

    public func disconnect() async throws {
        _ = try await sendRequest(command: "disconnect", arguments: ["terminateDebuggee": true])
    }

    // MARK: - JSON-RPC Communication

    func sendRequest(command: String, arguments: [String: Any]) async throws -> [String: Any] {
        guard isRunning else { throw DAPError.notRunning }

        let seq = nextSeq
        nextSeq += 1

        let message = buildRequest(seq: seq, command: command, arguments: arguments)
        guard let stdin else { throw DAPError.notRunning }

        let timeoutNs = Self.timeoutNanos(for: command)
        let boxed: SendableJSON = try await withCheckedThrowingContinuation { continuation in
            pendingRequests[seq] = continuation
            do {
                try stdin.write(contentsOf: message)
            } catch {
                pendingRequests.removeValue(forKey: seq)
                continuation.resume(throwing: error)
                return
            }

            Task {
                try? await Task.sleep(nanoseconds: timeoutNs)
                if let cont = self.removePending(seq: seq) {
                    cont.resume(throwing: DAPError.timeout)
                }
            }
        }
        guard let dict = boxed.value as? [String: Any] else {
            throw DAPError.invalidResponse("DAP response was not a JSON object")
        }
        return dict
    }

    /// Per-method timeout budget. Quick metadata queries fail fast (5s)
    /// so a wedged adapter doesn't appear "thinking" for a minute on a
    /// trivial threads/scopes call. Long-running commands (launch, the
    /// configurationDone fire-and-forget kick, restart) get a wider
    /// budget because the adapter does real work — compile, bridge
    /// install, initial steps that may host_call back to us. The new
    /// interleaved harn-dap responds to launch immediately and runs the
    /// VM in the background, so even launch shouldn't take long, but
    /// we leave a comfortable headroom for slow disks / cold caches.
    static func timeoutNanos(for command: String) -> UInt64 {
        switch command {
        case "threads", "stackTrace", "scopes", "variables", "evaluate", "pause", "harnPing":
            return 5_000_000_000
        case "setBreakpoints", "setExceptionBreakpoints", "next", "stepIn", "stepOut", "continue":
            return 10_000_000_000
        case "launch", "configurationDone", "restart", "initialize", "attach":
            return 60_000_000_000
        case "disconnect", "terminate":
            return 5_000_000_000
        default:
            return 30_000_000_000
        }
    }

    private func removePending(seq: Int) -> CheckedContinuation<SendableJSON, Error>? {
        pendingRequests.removeValue(forKey: seq)
    }

    private func buildRequest(seq: Int, command: String, arguments: [String: Any]) -> Data {
        var body: [String: Any] = ["seq": seq, "type": "request", "command": command]
        if !arguments.isEmpty { body["arguments"] = arguments }
        return encodeMessage(body)
    }

    private func encodeMessage(_ body: [String: Any]) -> Data {
        guard let json = try? JSONSerialization.data(withJSONObject: body) else { return Data() }
        let header = "Content-Length: \(json.count)\r\n\r\n"
        var data = Data(header.utf8)
        data.append(json)
        return data
    }

    /// Encode and write a DAP response to a server-initiated request
    /// (reverse request). Allocates a new client-side seq for the reply
    /// and correlates it to the original `requestSeq`.
    func sendServerRequestReply(
        requestSeq: Int,
        command: String,
        outcome: ServerRequestResult
    ) {
        let seq = nextSeq
        nextSeq += 1
        var body: [String: Any] = [
            "seq": seq,
            "type": "response",
            "request_seq": requestSeq,
            "command": command
        ]
        switch outcome {
        case .success(let payload):
            body["success"] = true
            if let payload { body["body"] = payload }
        case .failure(let message):
            body["success"] = false
            body["message"] = message
        }
        let data = encodeMessage(body)
        try? stdin?.write(contentsOf: data)
    }

    // MARK: - Response Parsing

    private func handleData(_ data: Data) async {
        buffer.append(data)
        await parseMessages()
    }

    private func parseMessages() async {
        while true {
            guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else { return }

            let headerData = buffer[buffer.startIndex..<headerEnd.lowerBound]
            guard let headerString = String(data: headerData, encoding: .utf8),
                  let contentLength = LSPProtocolFraming.contentLength(from: headerString) else {
                buffer.removeFirst()
                continue
            }

            let bodyStart = headerEnd.upperBound
            let bodyEnd = buffer.index(bodyStart, offsetBy: contentLength, limitedBy: buffer.endIndex)
            guard let end = bodyEnd, end <= buffer.endIndex else { return }

            let bodyData = buffer[bodyStart..<end]
            buffer.removeSubrange(buffer.startIndex..<end)

            if let json = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
                await handleMessage(json)
            }
        }
    }
}
