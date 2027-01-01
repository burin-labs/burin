//
//  LanguageServerClient.swift
//  LSPClient
//
//  Product-facing LSP client backed by the Swift toolchain's protocol models
//  and JSON-RPC transport.
//

import Foundation
import LanguageServerProtocol
import LanguageServerProtocolTransport

// MARK: - Inbound messages

private final class LSPInboundHandler: MessageHandler {
    private let notificationHandler: @Sendable (PublishDiagnosticsNotification) -> Void
    private let progressHandler: @Sendable (ProgressToken, Bool) -> Void

    init(
        notificationHandler: @escaping @Sendable (PublishDiagnosticsNotification) -> Void,
        progressHandler: @escaping @Sendable (ProgressToken, Bool) -> Void
    ) {
        self.notificationHandler = notificationHandler
        self.progressHandler = progressHandler
    }

    func handle(_ notification: some NotificationType) {
        if let progress = notification as? WorkDoneProgress {
            switch progress.value {
            case .begin: progressHandler(progress.token, false)
            case .end: progressHandler(progress.token, true)
            case .report: break
            }
        }
        if let diagnostics = notification as? PublishDiagnosticsNotification {
            notificationHandler(diagnostics)
        }
    }

    func handle<Request: RequestType>(
        _ request: Request,
        id: RequestID,
        reply: @Sendable @escaping (LSPResult<Request.Response>) -> Void
    ) {
        if request is CreateWorkDoneProgressRequest,
           let response = VoidResponse() as? Request.Response {
            reply(.success(response))
            return
        }
        reply(.failure(.methodNotFound(Request.method)))
    }
}

private final class TimedLSPReply<Response: ResponseType>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Response, Error>?

    init(_ continuation: CheckedContinuation<Response, Error>) {
        self.continuation = continuation
    }

    @discardableResult
    func resume(with result: Result<Response, Error>) -> Bool {
        lock.lock()
        guard let continuation else {
            lock.unlock()
            return false
        }
        self.continuation = nil
        lock.unlock()
        continuation.resume(with: result)
        return true
    }
}

// MARK: - Language Server Client

public actor LanguageServerClient {
    private struct ProgressWaiter {
        let forCompletion: Bool
        let after: Int
        let continuation: CheckedContinuation<Bool, Never>
    }

    let config: LanguageServerConfig
    private var connection: JSONRPCConnection?
    private var process: Process?
    private var stderrReadTask: Task<Void, Never>?
    private var isInitialized = false
    var serverCapabilities: LSPServerCapabilities = .none
    private var projectRoot = ""
    /// The text the server has for each open document, by URI.
    private var openDocuments: [String: (text: String, version: Int)] = [:]
    private var workProgress = LSPWorkProgress()
    private var progressWaiters: [UUID: ProgressWaiter] = [:]
    private var progressEvents: AsyncStream<(ProgressToken, Bool)>.Continuation?
    private var progressTask: Task<Void, Never>?
    private var progressSession: UUID?
    private var diagnosticsHandler: (@Sendable (LSPPublishDiagnostics) -> Void)?

    public init(config: LanguageServerConfig) {
        self.config = config
    }

    public func setDiagnosticsHandler(_ handler: @escaping @Sendable (LSPPublishDiagnostics) -> Void) {
        diagnosticsHandler = handler
    }

    // MARK: - Lifecycle

    public func start(projectRoot: String) async throws {
        self.projectRoot = projectRoot

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let events = AsyncStream<(ProgressToken, Bool)>.makeStream()
        let session = UUID()
        progressSession = session
        progressEvents = events.continuation
        progressTask = Task { [weak self] in
            for await (token, completed) in events.stream {
                await self?.receiveProgress(token: token, completed: completed, session: session)
            }
        }
        let inbound = LSPInboundHandler { [weak self] notification in
            Task { await self?.receive(notification) }
        } progressHandler: { token, completed in
            events.continuation.yield((token, completed))
        }
        #if canImport(ObjectiveC)
        let replies = PooledFileHandle(stdoutPipe.fileHandleForReading)
        #else
        let replies = stdoutPipe.fileHandleForReading
        #endif
        let rpc = JSONRPCConnection(
            name: "burin-\(config.languageId)-lsp",
            protocol: .lspProtocol,
            receiveFD: replies,
            sendFD: stdinPipe.fileHandleForWriting
        )
        rpc.start(receiveHandler: inbound)

        let child = Process()
        child.executableURL = URL(fileURLWithPath: config.executablePath)
        child.arguments = config.arguments
        child.standardInput = stdinPipe
        child.standardOutput = stdoutPipe
        child.standardError = stderrPipe
        child.currentDirectoryURL = URL(fileURLWithPath: projectRoot)
        child.environment = ProcessLaunchEnvironment.build()
        child.terminationHandler = { [weak self] terminated in
            let pid = terminated.processIdentifier
            Task { await self?.handleProcessTermination(processIdentifier: pid) }
        }

        connection = rpc
        process = child
        do {
            try ChildProcessLaunch.launch(child)
            startStderrDrain(handle: stderrPipe.fileHandleForReading)

            let rootURI = DocumentURI(filePath: projectRoot, isDirectory: true)
            let options: LSPAny? = config.initializationOptions.isEmpty
                ? nil
                : .dictionary(config.initializationOptions)
            let result = try await send(
                InitializeRequest(
                    processId: Int(ProcessInfo.processInfo.processIdentifier),
                    clientInfo: .init(name: "Burin"),
                    rootURI: rootURI,
                    initializationOptions: options,
                    capabilities: try Self.clientCapabilities(),
                    workspaceFolders: [
                        WorkspaceFolder(
                            uri: rootURI,
                            name: (projectRoot as NSString).lastPathComponent
                        )
                    ]
                )
            )
            serverCapabilities = LSPServerCapabilities(result.capabilities)
            rpc.send(InitializedNotification())
            isInitialized = true
        } catch {
            await stop()
            throw error
        }
    }

    private func startStderrDrain(handle: FileHandle) {
        stderrReadTask = Task.detached {
            handle.discardOutput()
        }
    }

    private static func clientCapabilities() throws -> ClientCapabilities {
        let json = """
        {
          "textDocument": {
            "completion": {
              "completionItem": {
                "snippetSupport": false,
                "documentationFormat": ["plaintext", "markdown"]
              }
            },
            "hover": {"contentFormat": ["plaintext", "markdown"]},
            "signatureHelp": {
              "signatureInformation": {
                "documentationFormat": ["plaintext", "markdown"],
                "parameterInformation": {"labelOffsetSupport": true}
              }
            },
            "definition": {},
            "references": {},
            "rename": {"prepareSupport": true},
            "documentSymbol": {"hierarchicalDocumentSymbolSupport": true},
            "codeAction": {
              "codeActionLiteralSupport": {
                "codeActionKind": {"valueSet": ["quickfix", "refactor", "source"]}
              }
            },
            "publishDiagnostics": {"relatedInformation": true}
          },
          "workspace": {
            "workspaceFolders": true,
            "didChangeConfiguration": {}
          },
          "window": {"workDoneProgress": true}
        }
        """
        return try JSONDecoder().decode(ClientCapabilities.self, from: Data(json.utf8))
    }

    public func stop() async {
        stderrReadTask?.cancel()
        stderrReadTask = nil
        if isInitialized, let connection {
            _ = try? await send(ShutdownRequest())
            connection.send(ExitNotification())
            connection.close()
        } else {
            connection?.close()
        }
        if let process, process.isRunning {
            process.terminationHandler = nil
            process.terminate()
        }
        clearProcessState()
    }

    private func handleProcessTermination(processIdentifier: pid_t) {
        guard process?.processIdentifier == processIdentifier else { return }
        clearProcessState()
    }

    private func clearProcessState() {
        stderrReadTask?.cancel()
        stderrReadTask = nil
        connection?.close()
        connection = nil
        process = nil
        isInitialized = false
        serverCapabilities = .none
        openDocuments.removeAll()
        progressSession = nil
        progressEvents?.finish()
        progressEvents = nil
        progressTask?.cancel()
        progressTask = nil
        for waiter in progressWaiters.values {
            waiter.continuation.resume(returning: false)
        }
        progressWaiters.removeAll()
        workProgress = LSPWorkProgress()
    }

    /// Await a server's initial workspace load after didOpen. Servers without
    /// work-done progress proceed after a short observation window.
    public func waitForInitialWorkspaceLoad(after completionCount: Int, startCount: Int) async -> Bool {
        if workProgress.active.isEmpty {
            guard await waitForProgress(forCompletion: false, after: startCount, timeout: 1) else {
                return true
            }
        }
        if workProgress.active.isEmpty { return true }
        return await waitForProgress(
            forCompletion: true,
            after: completionCount,
            timeout: config.requestTimeout
        )
    }

    public var progressCounts: (starts: Int, completions: Int) {
        (workProgress.starts, workProgress.completions)
    }

    private func receiveProgress(token: ProgressToken, completed: Bool, session: UUID) {
        guard progressSession == session else { return }
        workProgress.record(token: token, completed: completed)
        let completed = progressWaiters.compactMap { id, waiter -> UUID? in
            return workProgress.satisfies(forCompletion: waiter.forCompletion, after: waiter.after) ? id : nil
        }
        for id in completed {
            progressWaiters.removeValue(forKey: id)?.continuation.resume(returning: true)
        }
    }

    private func waitForProgress(forCompletion: Bool, after: Int, timeout: TimeInterval) async -> Bool {
        if workProgress.satisfies(forCompletion: forCompletion, after: after) { return true }
        let id = UUID()
        return await withCheckedContinuation { continuation in
            progressWaiters[id] = ProgressWaiter(
                forCompletion: forCompletion, after: after, continuation: continuation
            )
            Task {
                try? await Task.sleep(for: .seconds(timeout))
                progressWaiters.removeValue(forKey: id)?.continuation.resume(returning: false)
            }
        }
    }

    public func didChangeWorkspaceFolders(
        added: [(uri: String, name: String)],
        removed: [(uri: String, name: String)]
    ) throws {
        guard isInitialized, let connection else { return }
        let addedFolders = try added.map {
            WorkspaceFolder(uri: try DocumentURI(string: $0.uri), name: $0.name)
        }
        let removedFolders = try removed.map {
            WorkspaceFolder(uri: try DocumentURI(string: $0.uri), name: $0.name)
        }
        connection.send(
            DidChangeWorkspaceFoldersNotification(
                event: WorkspaceFoldersChangeEvent(added: addedFolders, removed: removedFolders)
            )
        )
    }

    public var isRunning: Bool {
        process?.isRunning == true && isInitialized
    }

    public var capabilities: LSPServerCapabilities {
        serverCapabilities
    }

    public func supports(_ feature: LSPServerFeature) -> Bool {
        serverCapabilities.supports(feature)
    }

    public var processIdentifier: pid_t? {
        guard let process, process.isRunning, process.processIdentifier > 0 else { return nil }
        return process.processIdentifier
    }

    // MARK: - Document Sync

    /// Opens the document, or brings it up to date if the server has it open.
    public func sendDocument(uri: String, content: String, version: Int, languageId: String?) async throws {
        if openDocuments[uri] == nil {
            try await openDocument(uri: uri, content: content, languageId: languageId)
        } else {
            try await updateDocument(uri: uri, content: content, version: version)
        }
    }

    public func openDocument(uri: String, content: String, languageId: String? = nil) async throws {
        guard isRunning, openDocuments[uri] == nil, let connection else { return }
        let documentURI = try DocumentURI(string: uri)
        openDocuments[uri] = (content, 1)
        connection.send(
            DidOpenTextDocumentNotification(
                textDocument: TextDocumentItem(
                    uri: documentURI,
                    language: Language(rawValue: languageId ?? config.languageId),
                    version: 1,
                    text: content
                )
            )
        )
    }

    /// Sends nothing when the server already has this text at this version.
    public func updateDocument(uri: String, content: String, version: Int) async throws {
        guard isRunning, let sent = openDocuments[uri], let connection else { return }
        guard version > sent.version || !content.isSameText(as: sent.text) else { return }
        let documentURI = try DocumentURI(string: uri)
        // Versions must rise, also when the caller has begun counting again.
        let version = max(version, sent.version + 1)
        openDocuments[uri] = (content, version)
        connection.send(
            DidChangeTextDocumentNotification(
                textDocument: VersionedTextDocumentIdentifier(documentURI, version: version),
                contentChanges: [
                    serverCapabilities.takesEdits
                        ? TextDocumentChange.event(from: sent.text, to: content)
                        : TextDocumentContentChangeEvent(text: content)
                ]
            )
        )
    }

    /// Brings the open documents up to date with their files, so that an answer
    /// does not name places in an earlier text.
    public func sendChangesOnDisk(except unsaved: Set<String>) async {
        for (uri, sent) in openDocuments where !unsaved.contains(uri) {
            if let text = try? String(contentsOfFile: LSPFileURI.filePath(from: uri), encoding: .utf8) {
                try? await updateDocument(uri: uri, content: text, version: sent.version)
            } else {
                try? await closeDocument(uri: uri)
            }
        }
    }

    public func closeDocument(uri: String) async throws {
        guard isRunning, let connection else { return }
        openDocuments.removeValue(forKey: uri)
        connection.send(
            DidCloseTextDocumentNotification(
                textDocument: TextDocumentIdentifier(try DocumentURI(string: uri))
            )
        )
    }

    func send<Request: RequestType>(_ request: Request) async throws -> Request.Response {
        guard let connection, process?.isRunning == true else { throw LSPError.notRunning }
        return try await withCheckedThrowingContinuation { continuation in
            let reply = TimedLSPReply(continuation)
            let requestID = connection.send(request) { result in
                reply.resume(with: result.mapError { $0 as Error })
            }
            Task { [timeout = config.requestTimeout] in
                try? await Task.sleep(for: .seconds(timeout))
                if reply.resume(with: .failure(LSPError.timeout)) {
                    connection.send(CancelRequestNotification(id: requestID))
                }
            }
        }
    }

    private func receive(_ notification: PublishDiagnosticsNotification) {
        let diagnostics = notification.diagnostics.map(LSPDiagnostic.init)
        diagnosticsHandler?(
            LSPPublishDiagnostics(uri: notification.uri.stringValue, diagnostics: diagnostics)
        )
    }
}
