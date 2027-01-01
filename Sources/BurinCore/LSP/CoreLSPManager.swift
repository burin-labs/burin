//
//  CoreLSPManager.swift
//  BurinCore
//
//  Manages LSP server lifecycle and routes requests — no @MainActor, no ObservableObject.
//  Can be used from BurinApp and other non-UI BurinCore callers.
//
//  Lifecycle:
//    1. init(projectRoot:registry:)
//    2. startServers(forExtensions:) — boots LSP servers for detected languages
//    3. Use gotoDefinition/findReferences/hover/etc. for queries
//    4. stopAll() on teardown
//

import Foundation
import LSPClient

// `@unchecked Sendable`: every mutable field is serialized — the server map,
// workspace roots, registry, and diagnostics cache live behind `MutexBox`es,
// and the two status/diagnostics callbacks are stored behind `MutexBox`es too
// (computed accessors below). `projectRoot` is immutable. This lets
// the diagnostics handler and the daemon's maintenance coordinator capture the
// manager in their `@Sendable` closures without a data race.
public final class CoreLSPManager: @unchecked Sendable {
    private static let logger = BurinLogger(subsystem: "com.burin.code", category: "CoreLSPManager")

    public let projectRoot: String
    public var registry: LSPServerRegistry { _registry.withLock { $0 } }
    private let _registry: MutexBox<LSPServerRegistry>
    private let projectDiscoveryEnabled: Bool
    private let workspaceTrust: WorkspaceTrustLevel?

    /// Additional workspace roots beyond the primary `projectRoot`.
    /// Managed via `addWorkspaceFolder` / `removeWorkspaceFolder`.
    /// Protected by `_additionalRoots` lock for thread safety.
    public var additionalRoots: [String] {
        _additionalRoots.withLock { $0 }
    }
    private let _additionalRoots = MutexBox(initialState: [String]())

    private struct RunningServer {
        let client: LanguageServerClient
        let selection: ResolvedLSPServer
    }

    private let servers = MutexBox(initialState: [String: RunningServer]())
    private struct DocumentSnapshot {
        let content: String
        let version: Int
    }
    private let documentSnapshots = MutexBox(initialState: [String: DocumentSnapshot]())

    /// Called when a server starts or fails. (languageId, success)
    /// Stored behind a lock so it can be set from one context and read from the
    /// server-start path on another without racing.
    public var onServerStatusChanged: ((String, Bool) -> Void)? {
        get { _onServerStatusChanged.withLock { $0 } }
        set { _onServerStatusChanged.withLock { $0 = newValue } }
    }
    private let _onServerStatusChanged = MutexBox<((String, Bool) -> Void)?>(initialState: nil)

    /// Called when diagnostics are published. Lock-protected for the same
    /// reason as `onServerStatusChanged` — the diagnostics handler fires on the
    /// `LanguageServerClient` actor's executor.
    public var onDiagnostics: ((LSPPublishDiagnostics) -> Void)? {
        get { _onDiagnostics.withLock { $0 } }
        set { _onDiagnostics.withLock { $0 = newValue } }
    }
    private let _onDiagnostics = MutexBox<((LSPPublishDiagnostics) -> Void)?>(initialState: nil)

    public init(
        projectRoot: String,
        registry: LSPServerRegistry? = nil,
        workspaceTrust: WorkspaceTrustLevel? = nil
    ) {
        self.projectRoot = LSPServerRegistry.normalizedPath(projectRoot)
        self.projectDiscoveryEnabled = registry == nil
        self.workspaceTrust = workspaceTrust
        self._registry = MutexBox(initialState: registry ?? LSPServerRegistry.forProject(
            projectRoot, workspaceTrust: workspaceTrust
        ))
    }

    /// Initialize with multiple project roots. The first root is the primary.
    public convenience init(
        projectRoot: String,
        additionalRoots: [String],
        registry: LSPServerRegistry? = nil,
        workspaceTrust: WorkspaceTrustLevel? = nil
    ) {
        self.init(projectRoot: projectRoot, registry: registry, workspaceTrust: workspaceTrust)
        let normalized = additionalRoots.map(LSPServerRegistry.normalizedPath)
        _additionalRoots.withLock { $0 = normalized }
    }

    /// Its servers end with it, so none outlives a turn, however that ends.
    /// One that is still starting keeps the manager until it has started.
    deinit {
        for running in servers.withLock({ Array($0.values) }) {
            Task { await running.client.stop() }
        }
    }

    /// All workspace roots (primary + additional).
    public var allProjectRoots: [String] {
        [projectRoot] + additionalRoots
    }

    // MARK: - Server Lifecycle

    /// Returns true if we have a running server for the given extension.
    public func hasServer(forExtension ext: String) -> Bool {
        refreshProjectRegistry()
        let candidates = registry.resolveCandidates(forExtension: ext)
        return servers.withLock { state in
            candidates.contains { candidate in
                state[candidate.sessionKey]?.selection == candidate
            }
        }
    }

    /// Availability must use the same package selection as diagnostics and edits.
    public func hasServer(forPath path: String) -> Bool {
        refreshProjectRegistry()
        return client(forExtension: fileExtension(path), sourcePath: path) != nil
    }

    /// Returns the set of language IDs with active servers.
    public var activeLanguageIds: Set<String> {
        servers.withLock { Set($0.values.map { $0.selection.languageId }) }
    }

    /// Start servers for the given file extensions. Skips already-running servers.
    public func startServers(forExtensions extensions: [String]) async {
        refreshProjectRegistry()
        for ext in extensions {
            await ensureServer(forExtension: ext)
        }
    }

    private func startServer(resolved: ResolvedLSPServer) async -> Bool {
        let config = LanguageServerConfig(
            languageId: resolved.languageId,
            executablePath: resolved.executablePath,
            arguments: resolved.arguments,
            fileExtensions: resolved.fileExtensions
        )
        let client = LanguageServerClient(config: config)

        await client.setDiagnosticsHandler { [weak self] publish in
            self?.setCachedDiagnostics(publish.diagnostics, for: publish.filePath)
            self?.onDiagnostics?(publish)
        }

        do {
            try await client.start(projectRoot: resolved.workspaceRoot ?? projectRoot)
            let documents = documentSnapshots.withLock { $0 }
            for (path, snapshot) in documents where resolved.fileExtensions.contains(fileExtension(path)) && resolved.contains(path: path) {
                let uri = LSPFileURI.uri(forPath: path)
                try? await client.openDocument(uri: uri, content: snapshot.content,
                                               languageId: documentLanguageId(forExtension: fileExtension(path)))
                if snapshot.version > 1 {
                    try? await client.updateDocument(uri: uri, content: snapshot.content, version: snapshot.version)
                }
            }
            servers.withLock { $0[resolved.sessionKey] = RunningServer(client: client, selection: resolved) }
            onServerStatusChanged?(resolved.languageId, true)
            return true
        } catch {
            await client.stop()
            return false
        }
    }

    /// Ensure a server is running for the given file extension.
    public func ensureServer(forExtension ext: String, sourcePath: String? = nil) async {
        refreshProjectRegistry()
        let candidates = registry.resolveCandidates(forExtension: ext, sourcePath: sourcePath)
        let available = registry.resolveCandidates(forExtension: ext)
        let normalizedExt = LSPServerRegistry.normalizedExtension(ext)
        let stale = servers.withLock { state -> [RunningServer] in
            let staleIds = state.compactMap { id, running -> String? in
                guard running.selection.fileExtensions.contains(normalizedExt)
                    || candidates.contains(where: { $0.sessionKey == id }) else { return nil }
                return available.contains(running.selection) ? nil : id
            }
            return staleIds.compactMap { state.removeValue(forKey: $0) }
        }
        for running in stale {
            await running.client.stop()
            onServerStatusChanged?(running.selection.languageId, false)
        }
        guard let languageId = candidates.first?.languageId else { return }
        if servers.withLock({ state in
            candidates.contains { candidate in
                state[candidate.sessionKey]?.selection == candidate
            }
        }) { return }
        for candidate in candidates {
            let started = await startServer(resolved: candidate)
            if started { return }
        }
        onServerStatusChanged?(languageId, false)
    }

    private func refreshProjectRegistry() {
        guard projectDiscoveryEnabled else { return }
        let discovered = LSPServerRegistry.forProject(projectRoot, workspaceTrust: workspaceTrust)
        _registry.withLock { $0 = discovered }
    }

    /// Stop all running servers.
    public func stopAll() async {
        let clients = servers.withLock { state -> [LanguageServerClient] in
            let vals = state.values.map(\.client)
            state.removeAll()
            return vals
        }

        for client in clients {
            await client.stop()
        }
    }

    private func client(forExtension ext: String, sourcePath: String) -> LanguageServerClient? {
        let candidates = registry.resolveCandidates(forExtension: ext, sourcePath: sourcePath)
        return servers.withLock { running in
            for candidate in candidates {
                if let selected = running[candidate.sessionKey], selected.selection == candidate {
                    return selected.client
                }
            }
            return nil
        }
    }

    private func fileExtension(_ path: String) -> String {
        URL(fileURLWithPath: path).pathExtension.lowercased()
    }

    private func documentLanguageId(forExtension ext: String) -> String? {
        switch ext {
        case "tsx": return "typescriptreact"
        case "jsx": return "javascriptreact"
        default: return nil // The selected server owns the document language.
        }
    }

    private func clientWithOpenDocument(
        path: String, waitForColdWorkspace: Bool = false
    ) async -> (LanguageServerClient, String)? {
        let ext = fileExtension(path)
        let wasRunning = hasServer(forPath: path)
        await ensureServer(forExtension: ext, sourcePath: path)
        guard let client = client(forExtension: ext, sourcePath: path) else { return nil }
        let progress = await client.progressCounts
        let unsaved = Set(documentSnapshots.withLock { $0.keys.map(LSPFileURI.uri(forPath:)) })
        await client.sendChangesOnDisk(except: unsaved)
        guard await openDocumentForFeature(client, path: path, ext: ext) else { return nil }
        if waitForColdWorkspace && !wasRunning {
            guard await client.waitForInitialWorkspaceLoad(
                after: progress.completions,
                startCount: progress.starts
            ) else { return nil }
        }
        return (client, LSPFileURI.uri(forPath: path))
    }

    private func openDocumentForFeature(_ client: LanguageServerClient, path: String, ext: String) async -> Bool {
        let snapshot = documentSnapshots.withLock { $0[path] }
        guard let content = snapshot?.content ?? (try? String(contentsOfFile: path, encoding: .utf8)) else { return false }
        do {
            try await client.openDocument(uri: LSPFileURI.uri(forPath: path), content: content,
                                          languageId: documentLanguageId(forExtension: ext))
            return true
        } catch {
            return false
        }
    }

    // MARK: - Document Sync

    public func openDocument(path: String, content: String) async {
        let ext = fileExtension(path)
        documentSnapshots.withLock { $0[path] = DocumentSnapshot(content: content, version: 1) }
        await ensureServer(forExtension: ext, sourcePath: path)
        guard let client = client(forExtension: ext, sourcePath: path) else { return }
        try? await client.openDocument(uri: LSPFileURI.uri(forPath: path), content: content,
                                      languageId: documentLanguageId(forExtension: ext))
    }

    public func updateDocument(path: String, content: String, version: Int) async {
        let ext = fileExtension(path)
        documentSnapshots.withLock { $0[path] = DocumentSnapshot(content: content, version: version) }
        await ensureServer(forExtension: ext, sourcePath: path)
        guard let client = client(forExtension: ext, sourcePath: path) else { return }
        let uri = LSPFileURI.uri(forPath: path)
        try? await client.openDocument(uri: uri, content: content,
                                      languageId: documentLanguageId(forExtension: ext))
        try? await client.updateDocument(uri: uri, content: content, version: version)
    }

    public func closeDocument(path: String) async {
        let ext = fileExtension(path)
        documentSnapshots.withLock { $0.removeValue(forKey: path) }
        guard let client = client(forExtension: ext, sourcePath: path) else { return }
        try? await client.closeDocument(uri: LSPFileURI.uri(forPath: path))
    }

    // MARK: - IDE Features

    public func gotoDefinition(path: String, line: Int, character: Int) async -> [LSPLocation] {
        guard let prepared = await clientWithOpenDocument(path: path) else { return [] }
        let (client, uri) = prepared
        return (try? await client.definition(uri: uri, line: line, character: character)) ?? []
    }

    public func findReferences(path: String, line: Int, character: Int) async -> [LSPLocation] {
        let query = await referenceQuery(path: path, line: line, character: character)
        return query.locations
    }

    public func referenceQuery(path: String, line: Int, character: Int) async -> LSPReferenceQuery {
        guard let prepared = await clientWithOpenDocument(path: path, waitForColdWorkspace: true) else {
            return LSPReferenceQuery(success: false, locations: [])
        }
        let (client, uri) = prepared
        guard await client.isRunning else {
            return LSPReferenceQuery(success: false, locations: [])
        }
        do {
            let locations = try await client.references(
                uri: uri, line: line, character: character
            )
            return LSPReferenceQuery(success: true, locations: locations)
        } catch {
            return LSPReferenceQuery(success: false, locations: [])
        }
    }

    public func hover(path: String, line: Int, character: Int) async -> LSPHoverResult? {
        guard let prepared = await clientWithOpenDocument(path: path) else { return nil }
        let (client, uri) = prepared
        return try? await client.hover(uri: uri, line: line, character: character)
    }

    public func rename(path: String, line: Int, character: Int, newName: String) async -> LSPWorkspaceEdit? {
        guard let prepared = await clientWithOpenDocument(path: path, waitForColdWorkspace: true) else { return nil }
        let (client, uri) = prepared
        return try? await client.rename(uri: uri, line: line, character: character, newName: newName)
    }

    public func documentSymbols(path: String) async -> [LSPSymbolInfo] {
        guard let prepared = await clientWithOpenDocument(path: path) else { return [] }
        let (client, uri) = prepared
        return (try? await client.documentSymbols(uri: uri)) ?? []
    }

    public func documentSymbolsHierarchical(path: String) async -> [LSPDocumentSymbol] {
        guard let prepared = await clientWithOpenDocument(path: path) else { return [] }
        let (client, uri) = prepared
        return (try? await client.documentSymbolsHierarchical(uri: uri)) ?? []
    }

    public func workspaceSymbols(query: String) async -> [LSPSymbolInfo] {
        let clients = servers.withLock { $0.values.map(\.client) }

        var all: [LSPSymbolInfo] = []
        for client in clients {
            if let symbols = try? await client.workspaceSymbols(query: query) {
                all.append(contentsOf: symbols)
            }
        }
        return all
    }

    public func diagnostics(path: String) async {
        _ = await clientWithOpenDocument(path: path)
    }

    public func diagnosticsForFile(path: String) -> [LSPDiagnostic] {
        cachedDiagnostics.withLock { $0[path] } ?? []
    }

    /// Request code actions for a specific diagnostic range.
    /// Returns actions like "Add missing import", "Remove unused variable", etc.
    public func codeActions(path: String, range: LSPRange, diagnostics: [LSPDiagnostic]) async -> [LSPCodeAction] {
        guard let prepared = await clientWithOpenDocument(path: path) else { return [] }
        let (client, uri) = prepared
        return (try? await client.codeActions(uri: uri, range: range, diagnostics: diagnostics)) ?? []
    }

    /// Auto-fix import errors in a file using LSP code actions.
    /// Opens the document, waits for diagnostics, requests code actions for import errors,
    /// and applies the fixes. Returns the number of imports fixed.
    public func autoFixImports(path: String) async -> Int {
        let ext = fileExtension(path)
        await ensureServer(forExtension: ext, sourcePath: path)
        guard let client = client(forExtension: ext, sourcePath: path) else { return 0 }

        let uri = LSPFileURI.uri(forPath: path)
        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else { return 0 }

        // Open the document and wait for diagnostics
        try? await client.openDocument(uri: uri, content: content, languageId: ext)

        // Wait briefly for diagnostics to arrive
        try? await Task.sleep(nanoseconds: 2_000_000_000) // 2 seconds

        // Get diagnostics from our cache
        let diags = onDiagnostics != nil ? (cachedDiagnostics.withLock { $0[path] } ?? []) : []

        // Filter for import-related diagnostics
        let importDiags = diags.filter { diag in
            diag.message.contains("Cannot find") ||
            diag.message.contains("not found") ||
            diag.message.contains("is not a module") ||
            diag.message.contains("Could not find")
        }

        guard !importDiags.isEmpty else { return 0 }

        var fixCount = 0
        for diag in importDiags {
            let range = LSPRange(
                start: LSPPosition(line: diag.range.start.line, character: diag.range.start.character),
                end: LSPPosition(line: diag.range.end.line, character: diag.range.end.character)
            )
            let actions = (try? await client.codeActions(
                uri: uri,
                range: range,
                diagnostics: [diag]
            )) ?? []

            // Apply "Add import" or "Fix import" actions
            for action in actions where action.edit != nil {
                if action.title.contains("import") || action.title.contains("Import") || action.isPreferred {
                    if let edit = action.edit {
                        applyWorkspaceEdit(edit)
                        fixCount += 1
                    }
                    break // one fix per diagnostic
                }
            }
        }

        return fixCount
    }

    /// Apply a workspace edit to disk.
    private func applyWorkspaceEdit(_ edit: LSPWorkspaceEdit) {
        for (uri, textEdits) in edit.changes {
            let filePath = LSPFileURI.filePath(from: uri)
            do {
                let place = try ToolPath(filePath, roots: allProjectRoots)
                guard let content = try place.read().flatMap({ String(bytes: $0, encoding: .utf8) }) else { continue }
                try place.write(Data(LSPWorkspaceEditApplier.apply(textEdits, to: content).utf8))
            } catch {
                Self.logger.warning("An import fix was not applied: \(error.localizedDescription)")
            }
        }
    }

    /// Cached diagnostics for autoFixImports.
    ///
    /// Backed by `MutexBox` (like `servers` and `_additionalRoots`) because the
    /// write happens on the `LanguageServerClient` actor's executor via the
    /// diagnostics handler closure, while reads run on RPC/agent caller threads
    /// (e.g. the daemon's concurrent LSP RPC dispatch). An unsynchronized Swift
    /// Dictionary shared across those threads is undefined behavior.
    private let cachedDiagnostics = MutexBox(initialState: [String: [LSPDiagnostic]]())

    /// Single locked write seam for `cachedDiagnostics`. Used by the diagnostics
    /// handler closure; also the hook concurrency tests drive to exercise the
    /// locked path directly without booting a real LSP server.
    func setCachedDiagnostics(_ diagnostics: [LSPDiagnostic], for path: String) {
        cachedDiagnostics.withLock { $0[path] = diagnostics }
    }

    /// Callback to receive diagnostic publications
    public struct DiagnosticPublish {
        public let filePath: String
        public let diagnostics: [LSPDiagnostic]
    }

    // MARK: - Workspace Folder Management

    /// Add a workspace folder and notify all running LSP servers.
    public func addWorkspaceFolder(_ path: String) async {
        let normalized = LSPServerRegistry.normalizedPath(path)
        let added = _additionalRoots.withLock { roots -> Bool in
            guard !roots.contains(normalized), normalized != projectRoot else { return false }
            roots.append(normalized)
            return true
        }
        guard added else { return }

        let name = (normalized as NSString).lastPathComponent
        let uri = LSPFileURI.uri(forPath: normalized)
        let clients = servers.withLock { $0.values.map(\.client) }
        for client in clients {
            try? await client.didChangeWorkspaceFolders(
                added: [(uri: uri, name: name)],
                removed: []
            )
        }
    }

    /// Remove a workspace folder and notify all running LSP servers.
    public func removeWorkspaceFolder(_ path: String) async {
        let normalized = LSPServerRegistry.normalizedPath(path)
        let removed = _additionalRoots.withLock { roots -> Bool in
            guard let idx = roots.firstIndex(of: normalized) else { return false }
            roots.remove(at: idx)
            return true
        }
        guard removed else { return }

        let name = (normalized as NSString).lastPathComponent
        let uri = LSPFileURI.uri(forPath: normalized)
        let clients = servers.withLock { $0.values.map(\.client) }
        for client in clients {
            try? await client.didChangeWorkspaceFolders(
                added: [],
                removed: [(uri: uri, name: name)]
            )
        }
    }

}
