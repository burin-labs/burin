//
//  LSPManager.swift
//  burin
//
//  Manages multiple language server instances, routes requests to the right server
//  based on file extension, and exposes IDE features + LLM-facing tools.
//

import Foundation
import os
import LSPClient
import BurinCore

private let lspLog = Logger(subsystem: "com.burin.code", category: "LSP")
private let ruleEngineServerId = "harn-rule-engine"

@MainActor
class LSPManager: ObservableObject {
    static let shared = LSPManager()

    @Published private var serverStatus: [String: Bool] = [:]

    private var servers: [String: LanguageServerClient] = [:]
    private var serverSelections: [String: ResolvedLSPServer] = [:]
    /// Servers being started, by their first candidate. Requests wait for
    /// these: one sent to a server that is not running yet comes back empty.
    private var startingServers: [String: Task<Void, Never>] = [:]
    private var projectRoot: String = ""
    private var registry: LSPServerRegistry
    private let projectDiscoveryEnabled: Bool
    private let projectRegistry: (String) -> LSPServerRegistry
    private var diagnosticsByOwner: [String: [String: [DiagnosticEntry]]] = [:]
    private var openDocuments: [String: OpenDocumentSnapshot] = [:]
    /// How many editors show each file. Split panes can share one, and the
    /// file stays open in its language servers until the last pane goes.
    private var editorCounts: [String: Int] = [:]
    /// F19 mitigation: per-instance LSP-process registry. The previous
    /// implementation shelled out to `pkill -f <execName>` to clear
    /// orphans, which would kill ANY process on the system whose
    /// command line contained the executable name — including LSPs run
    /// by other editors and CI smoke processes. A malicious project
    /// could plant a binary at ./node_modules/.bin/<lsp> to weaponise
    /// it. We now only ever kill PIDs that this manager spawned.
    private var trackedLSPPids: [String: Set<pid_t>] = [:]

    private struct OpenDocumentSnapshot {
        var content: String
        var version: Int
        var languageId: String?
        /// Whether `content` still has to be sent.
        var isWaiting = false
    }

    /// Counts down to sending each file's latest text.
    private var typingPauses: [String: Task<Void, Never>] = [:]
    /// The last send of each file; the next one waits for it.
    private var sends: [String: Task<Void, Never>] = [:]
    /// Long enough to skip most keys, short enough for diagnostics to feel live.
    static let typingPause = Duration.milliseconds(300)

    init(
        registry: LSPServerRegistry? = nil,
        projectRegistry: @escaping (String) -> LSPServerRegistry = { LSPServerRegistry.forProject($0) }
    ) {
        self.projectRegistry = projectRegistry
        self.registry = registry ?? LSPServerRegistry()
        projectDiscoveryEnabled = registry == nil
    }

    func configure(projectRoot: String) {
        let isAnotherProject = self.projectRoot != projectRoot
        if isAnotherProject { stopAll() }
        self.projectRoot = projectRoot
        RuleEngineSettingsStore.shared.load(projectRoot: projectRoot)
        guard projectDiscoveryEnabled else { return }
        let hadServers = !registry.supportedExtensions.isEmpty
        registry = projectRegistry(projectRoot)
        // Trust was taken away, or given while files were already open. Another
        // project's files can be open too: its tabs come back before this.
        if registry.supportedExtensions.isEmpty {
            stopAll()
        } else if isAnotherProject || !hadServers {
            for path in openDocuments.keys {
                Task {
                    await ensureServer(forExtension: fileExtension(path), sourcePath: path)
                    await ensureRuleEngineServer()
                }
            }
        }
    }

    // MARK: - Server Lifecycle

    func ensureServer(forExtension ext: String, sourcePath: String? = nil) async {
        // The first project scan can finish after configure(projectRoot:).
        // Resolve again before starting a server so new toolchain metadata and
        // a later workspace-trust grant are visible in the same IDE session.
        // Refresh before consulting a running server: a rescan can also replace
        // or remove its project-pinned executable.
        if projectDiscoveryEnabled && !projectRoot.isEmpty { registry = projectRegistry(projectRoot) }
        let candidates = registry.resolveCandidates(forExtension: ext, sourcePath: sourcePath)
        let available = registry.resolveCandidates(forExtension: ext)
        let normalizedExt = LSPServerRegistry.normalizedExtension(ext)
        let staleIds = serverSelections.compactMap { id, selection -> String? in
            guard selection.fileExtensions.contains(normalizedExt) else { return nil }
            return available.contains(selection) ? nil : id
        }
        for id in staleIds {
            let client = servers.removeValue(forKey: id)
            serverSelections.removeValue(forKey: id)
            serverStatus.removeValue(forKey: id)
            removeDiagnostics(owner: id)
            await client?.stop()
        }
        guard let preferred = candidates.first else { return }
        if let start = startingServers[preferred.sessionKey] { return await start.value }
        if candidates.contains(where: {
            serverSelections[$0.sessionKey] == $0 && servers[$0.sessionKey] != nil
        }) { return }
        let start = Task {
            for candidate in candidates where await startServer(resolved: candidate) { return }
            NotificationManager.shared.addNotification(.error("Failed to start \(preferred.serverName) LSP server"))
        }
        startingServers[preferred.sessionKey] = start
        await start.value
        if startingServers[preferred.sessionKey] == start { startingServers.removeValue(forKey: preferred.sessionKey) }
    }

    private func startServer(resolved: ResolvedLSPServer) async -> Bool {
        let serverId = resolved.sessionKey

        let config = LanguageServerConfig(
            languageId: resolved.languageId,
            executablePath: resolved.executablePath,
            arguments: resolved.arguments,
            fileExtensions: resolved.fileExtensions,
            initializationOptions: resolved.languageId == "harn"
                ? RuleEngineSettingsStore.shared.initializationOptions
                : [:]
        )
        let client = LanguageServerClient(config: config)
        servers[serverId] = client
        serverSelections[serverId] = resolved

        // Wire up diagnostics handler
        await client.setDiagnosticsHandler { [weak self] publish in
            Task { @MainActor in
                guard let self = self else { return }
                self.handlePublishedDiagnostics(publish, owner: serverId)
            }
        }

        let serverName = resolved.serverName

        // F19: kill only LSP processes WE spawned on previous runs of this
        // session — never `pkill -f`. The first time this runs in a session
        // there are no tracked PIDs, so nothing happens (the OS already
        // reaped the previous process when the app exited).
        terminateTrackedLSPProcesses(forLanguageId: serverId)

        lspLog.info("[LSP] Starting \(serverName): executable=\(resolved.executablePath) args=\(resolved.arguments)")

        do {
            try await client.start(projectRoot: resolved.workspaceRoot ?? projectRoot)
            guard servers[serverId] === client else {
                await client.stop()
                return true
            }
            serverStatus[serverId] = true
            await reopenDocuments { path in
                resolved.fileExtensions.contains(fileExtension(path)) && resolved.contains(path: path)
            }
            // F19: record the PID so we can target it for orphan cleanup
            // on the next restart without resorting to system-wide `pkill`.
            if let pid = await client.processIdentifier {
                trackedLSPPids[serverId, default: []].insert(pid)
            }
            lspLog.info("[LSP] \(serverName) started successfully")
            NotificationManager.shared.addNotification(
                .success("LSP server started: \(serverName)")
            )
            return true
        } catch {
            await client.stop()
            // Stopped for another project, whose server may have the name by now.
            guard servers[serverId] === client else { return true }
            servers.removeValue(forKey: serverId)
            serverStatus[serverId] = false
            lspLog.error("[LSP] \(serverName) failed to start: \(error.localizedDescription)")
            return false
        }
    }

    private func ensureRuleEngineServer() async {
        guard RuleEngineSettingsStore.shared.settings.enabled else { return }
        guard servers[ruleEngineServerId] == nil else { return }
        guard let resolved = registry.resolve(forExtension: "harn") else { return }

        let config = LanguageServerConfig(
            languageId: ruleEngineServerId,
            executablePath: resolved.executablePath,
            arguments: resolved.arguments,
            fileExtensions: [],
            initializationOptions: RuleEngineSettingsStore.shared.initializationOptions
        )
        let client = LanguageServerClient(config: config)
        servers[ruleEngineServerId] = client

        await client.setDiagnosticsHandler { [weak self] publish in
            Task { @MainActor in
                guard let self = self else { return }
                self.handlePublishedDiagnostics(publish, owner: ruleEngineServerId)
            }
        }

        terminateTrackedLSPProcesses(forLanguageId: ruleEngineServerId)
        lspLog.info("[LSP] Starting Harn rule engine: executable=\(resolved.executablePath) args=\(resolved.arguments)")

        do {
            try await client.start(projectRoot: projectRoot)
            guard servers[ruleEngineServerId] === client else { return await client.stop() }
            serverStatus[ruleEngineServerId] = true
            if let pid = await client.processIdentifier {
                trackedLSPPids[ruleEngineServerId, default: []].insert(pid)
            }
            await reopenDocuments { fileExtension($0) != "harn" }
            lspLog.info("[LSP] Harn rule engine started successfully")
        } catch {
            guard servers[ruleEngineServerId] === client else { return }
            servers.removeValue(forKey: ruleEngineServerId)
            serverStatus[ruleEngineServerId] = false
            lspLog.error("[LSP] Harn rule engine failed to start: \(error.localizedDescription)")
        }
    }

    /// F19: send SIGTERM only to PIDs WE spawned for the given language id
    /// during this session. Drops PIDs that are already dead. Replaces
    /// `pkill -f <execName>`, which would kill matching processes
    /// spawned by other editors.
    private func terminateTrackedLSPProcesses(forLanguageId langId: String) {
        guard let pids = trackedLSPPids[langId], !pids.isEmpty else { return }
        // 0 = no signal, just probe whether the process is still alive
        // and owned by us. If kill(pid, 0) returns 0 the process is
        // ours; if it returns ESRCH it's already gone.
        for pid in pids where kill(pid, 0) == 0 {
            _ = kill(pid, SIGTERM)
        }
        trackedLSPPids[langId] = nil
    }

    private func handlePublishedDiagnostics(_ publish: LSPPublishDiagnostics, owner: String) {
        let filePath = publish.filePath
        let entries = publish.diagnostics.map { diag -> DiagnosticEntry in
            let severity: DiagnosticEntry.Severity
            switch diag.severity {
            case 1: severity = .error
            case 2: severity = .warning
            case 3: severity = .info
            case 4: severity = .hint
            default: severity = .hint
            }
            return DiagnosticEntry(
                filePath: filePath,
                line: diag.range.start.line,
                startCharacter: diag.range.start.character,
                endCharacter: diag.range.end.character,
                message: diag.message,
                severity: severity,
                source: diag.source,
                code: diag.code,
                repairId: diag.repairId,
                safety: diag.safety
            )
        }
        diagnosticsByOwner[filePath, default: [:]][owner] = entries
        publishMergedDiagnostics(forFile: filePath)
    }

    private func publishMergedDiagnostics(forFile path: String) {
        let merged = diagnosticsByOwner[path]?
            .keys
            .sorted()
            .flatMap { diagnosticsByOwner[path]?[$0] ?? [] } ?? []
        DiagnosticsManager.shared.updateDiagnostics(forFile: path, entries: merged)
    }

    private func removeDiagnostics(owner: String) {
        let paths = Array(diagnosticsByOwner.keys)
        for path in paths {
            diagnosticsByOwner[path]?[owner] = nil
            if diagnosticsByOwner[path]?.isEmpty == true {
                diagnosticsByOwner.removeValue(forKey: path)
                DiagnosticsManager.shared.clearDiagnostics(forFile: path)
            } else {
                publishMergedDiagnostics(forFile: path)
            }
        }
    }

    func stopAll() {
        for (_, client) in servers {
            Task { await client.stop() }
        }
        servers.removeAll()
        startingServers.removeAll()
        serverSelections.removeAll()
        serverStatus.removeAll()
        diagnosticsByOwner.removeAll()
        DiagnosticsManager.shared.clearAll()
    }

    func restartRuleEngine() {
        let client = servers[ruleEngineServerId]
        servers.removeValue(forKey: ruleEngineServerId)
        serverStatus.removeValue(forKey: ruleEngineServerId)
        removeDiagnostics(owner: ruleEngineServerId)
        guard !projectRoot.isEmpty else { return }
        Task {
            await client?.stop()
            await ensureRuleEngineServer()
        }
    }

    func restartAll() {
        let selections = Array(serverSelections.values)
        stopAll()
        guard !projectRoot.isEmpty else { return }
        for selection in selections {
            guard let ext = selection.fileExtensions.first else { continue }
            Task { await ensureServer(forExtension: ext, sourcePath: selection.workspaceRoot ?? projectRoot) }
        }
    }

    func restartServer(forExtension ext: String) {
        let normalized = LSPServerRegistry.normalizedExtension(ext)
        let selections = serverSelections.filter { $0.value.fileExtensions.contains(normalized) }
        for (id, selection) in selections {
            let client = servers.removeValue(forKey: id)
            serverSelections.removeValue(forKey: id)
            serverStatus.removeValue(forKey: id)
            removeDiagnostics(owner: id)
            Task {
                await client?.stop()
                await ensureServer(forExtension: ext, sourcePath: selection.workspaceRoot ?? projectRoot)
            }
        }
    }

    private func primaryClientEntry(forExtension ext: String, sourcePath: String) -> (id: String, client: LanguageServerClient)? {
        for resolved in registry.resolveCandidates(forExtension: ext, sourcePath: sourcePath) {
            if serverSelections[resolved.sessionKey] == resolved,
               let client = servers[resolved.sessionKey] {
                return (resolved.sessionKey, client)
            }
        }
        return nil
    }

    private func client(forExtension ext: String, sourcePath: String) -> LanguageServerClient? {
        primaryClientEntry(forExtension: ext, sourcePath: sourcePath)?.client
    }

    private func ruleEngineClientEntry(forExtension ext: String) -> (id: String, client: LanguageServerClient)? {
        guard ext != "harn", let client = servers[ruleEngineServerId] else { return nil }
        return (ruleEngineServerId, client)
    }

    private func documentClientEntries(forExtension ext: String, sourcePath: String) -> [(id: String, client: LanguageServerClient)] {
        [primaryClientEntry(forExtension: ext, sourcePath: sourcePath), ruleEngineClientEntry(forExtension: ext)].compactMap { $0 }
    }

    private func fileExtension(_ path: String) -> String {
        URL(fileURLWithPath: path).pathExtension.lowercased()
    }

    private func readFileContent(path: String) -> String? {
        do {
            return try String(contentsOfFile: path, encoding: .utf8)
        } catch {
            lspLog.error("[LSP] Failed to read document \(path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return nil
        }
    }

    /// Gives a server that has just started every open file it serves. Servers
    /// that have the text already are not sent it again.
    private func reopenDocuments(where serves: (String) -> Bool) async {
        for path in openDocuments.keys where serves(path) {
            openDocuments[path]?.isWaiting = true
            await sendWaitingText(of: path)
        }
    }

    private func send(_ snapshot: OpenDocumentSnapshot, of path: String, to client: LanguageServerClient) async {
        do {
            try await client.sendDocument(
                uri: "file://\(path)", content: snapshot.content, version: snapshot.version, languageId: snapshot.languageId
            )
        } catch {
            lspLog.error("[LSP] Failed to send \(path, privacy: .private(mask: .hash)) at version \(snapshot.version): \(error.localizedDescription)")
        }
    }

    /// Every request about a file goes through here first, so that its server
    /// answers for the text on screen. Returns once the text has been sent.
    func sendWaitingText(of path: String) async {
        typingPauses.removeValue(forKey: path)?.cancel()
        if openDocuments[path]?.isWaiting == true, var snapshot = openDocuments[path] {
            snapshot.isWaiting = false
            openDocuments[path] = snapshot
            let clients = documentClientEntries(forExtension: fileExtension(path), sourcePath: path).map(\.client)
            let previous = sends[path]
            sends[path] = Task {
                await previous?.value
                for client in clients { await send(snapshot, of: path, to: client) }
                if openDocuments[path]?.version == snapshot.version { postTextSettled(path) }
            }
        }
        await sends[path]?.value
    }

    /// Its language servers have this file's current text: ask them again now.
    private func postTextSettled(_ path: String) {
        guard !documentClientEntries(forExtension: fileExtension(path), sourcePath: path).isEmpty else { return }
        NotificationCenter.default.post(name: .editorTextSettled, object: nil, userInfo: ["filePath": path])
    }

    private func openDocumentForFeature(
        client: LanguageServerClient,
        uri: String,
        path: String,
        ext: String
    ) async {
        await sendWaitingText(of: path)
        // An open file was sent when it was opened, with its unsaved edits.
        guard openDocuments[path] == nil, let content = readFileContent(path: path) else { return }
        let langId = Self.documentLanguageId(forExtension: ext)
        do {
            try await client.openDocument(uri: uri, content: content, languageId: langId)
        } catch {
            lspLog.error("[LSP] Failed to sync document for feature request \(path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
        }
    }

    // MARK: - Document Sync

    /// An editor started showing `path`. Balance with `closeDocument(path:)`.
    func openDocument(path: String, content: String) async {
        let editors = editorCounts[path, default: 0] + 1
        editorCounts[path] = editors
        let ext = fileExtension(path)
        // TSX/JSX need distinct languageId for proper JSX parsing
        let langId = Self.documentLanguageId(forExtension: ext)
        // Recorded first: a server that starts now is sent every open file.
        if editors == 1 || openDocuments[path] == nil {
            openDocuments[path] = OpenDocumentSnapshot(content: content, version: 1, languageId: langId, isWaiting: true)
        } else {
            // The text can have changed before this editor appeared, as when a
            // tab is closed and opened again. The version only ever rises.
            updateDocument(path: path, content: content)
        }
        await ensureServer(forExtension: ext, sourcePath: path)
        if ext != "harn" {
            await ensureRuleEngineServer()
        }
        // The editor can close while its server is still starting.
        guard editorCounts[path] != nil else { return }
        await sendWaitingText(of: path)
    }

    static func documentLanguageId(forExtension ext: String) -> String {
        languageIdForExtension(ext)
            ?? LanguageRegistry.shared.language(forExtension: ext)?.id
            ?? ext
    }

    /// Notes a file's new text and sends it once typing pauses. A request that
    /// needs it sooner sends it at once.
    func updateDocument(path: String, content: String) {
        // Every pane showing the file reports the same change.
        guard let snapshot = openDocuments[path], !snapshot.content.isSameText(as: content) else { return }
        note(content, of: path)
        typingPauses[path]?.cancel()
        typingPauses[path] = Task {
            try? await Task.sleep(for: Self.typingPause)
            if !Task.isCancelled { await sendWaitingText(of: path) }
        }
    }

    private func note(_ content: String, of path: String) {
        let last = openDocuments[path]
        openDocuments[path] = OpenDocumentSnapshot(
            content: content,
            version: (last?.version ?? 1) + 1,
            languageId: last?.languageId ?? Self.documentLanguageId(forExtension: fileExtension(path)),
            isWaiting: true
        )
    }

    func closeDocument(path: String) async {
        if let editors = editorCounts[path], editors > 1 {
            editorCounts[path] = editors - 1
            return
        }
        editorCounts.removeValue(forKey: path)
        let ext = fileExtension(path)
        let uri = "file://\(path)"
        openDocuments.removeValue(forKey: path)
        typingPauses.removeValue(forKey: path)?.cancel()
        await sends.removeValue(forKey: path)?.value
        // Another tab can have opened the file again meanwhile.
        guard editorCounts[path] == nil else { return }
        for entry in documentClientEntries(forExtension: ext, sourcePath: path) {
            do {
                try await entry.client.closeDocument(uri: uri)
            } catch {
                lspLog.error("[LSP] Failed to close document for \(entry.id, privacy: .public) \(path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            }
        }
    }

    // MARK: - IDE Features

    func gotoDefinition(path: String, line: Int, character: Int) async -> [LSPLocation] {
        let ext = fileExtension(path)
        // Ensure LSP server is running for this file type
        await ensureServer(forExtension: ext, sourcePath: path)
        guard let client = client(forExtension: ext, sourcePath: path) else { return [] }
        let uri = "file://\(path)"
        // Ensure document is open with the server
        await openDocumentForFeature(client: client, uri: uri, path: path, ext: ext)
        do {
            return try await client.definition(uri: uri, line: line, character: character)
        } catch {
            lspLog.error("[LSP] Definition request failed for \(path, privacy: .private(mask: .hash)):\(line):\(character): \(error.localizedDescription)")
            return []
        }
    }

    func findReferences(path: String, line: Int, character: Int) async -> [LSPLocation] {
        let ext = fileExtension(path)
        await ensureServer(forExtension: ext, sourcePath: path)
        guard let client = client(forExtension: ext, sourcePath: path) else { return [] }
        let uri = "file://\(path)"
        await openDocumentForFeature(client: client, uri: uri, path: path, ext: ext)
        do {
            return try await client.references(uri: uri, line: line, character: character)
        } catch {
            lspLog.error("[LSP] References request failed for \(path, privacy: .private(mask: .hash)):\(line):\(character): \(error.localizedDescription)")
            return []
        }
    }

    func hover(path: String, line: Int, character: Int) async -> LSPHoverResult? {
        let ext = fileExtension(path)
        await ensureServer(forExtension: ext, sourcePath: path)
        guard let client = client(forExtension: ext, sourcePath: path) else { return nil }
        let uri = "file://\(path)"
        await openDocumentForFeature(client: client, uri: uri, path: path, ext: ext)
        do {
            return try await client.hover(uri: uri, line: line, character: character)
        } catch {
            lspLog.error("[LSP] Hover request failed for \(path, privacy: .private(mask: .hash)):\(line):\(character): \(error.localizedDescription)")
            return nil
        }
    }

    func rename(path: String, line: Int, character: Int, newName: String) async -> LSPWorkspaceEdit? {
        let ext = fileExtension(path)
        await ensureServer(forExtension: ext, sourcePath: path)
        guard let client = client(forExtension: ext, sourcePath: path) else { return nil }
        let uri = "file://\(path)"
        await openDocumentForFeature(client: client, uri: uri, path: path, ext: ext)
        do {
            return try await client.rename(uri: uri, line: line, character: character, newName: newName)
        } catch {
            lspLog.error("[LSP] Rename request failed for \(path, privacy: .private(mask: .hash)):\(line):\(character): \(error.localizedDescription)")
            return nil
        }
    }

    func completions(path: String, line: Int, character: Int) async -> [LSPCompletionItem] {
        let ext = fileExtension(path)
        guard let client = client(forExtension: ext, sourcePath: path) else { return [] }
        let uri = "file://\(path)"
        await sendWaitingText(of: path)
        do {
            return try await client.completions(uri: uri, line: line, character: character)
        } catch {
            lspLog.error("[LSP] Completions request failed for \(path, privacy: .private(mask: .hash)):\(line):\(character): \(error.localizedDescription)")
            return []
        }
    }

    func signatureHelp(path: String, line: Int, character: Int) async -> LSPSignatureHelp? {
        let ext = fileExtension(path)
        guard let client = client(forExtension: ext, sourcePath: path) else { return nil }
        let uri = "file://\(path)"
        await sendWaitingText(of: path)
        do {
            return try await client.signatureHelp(uri: uri, line: line, character: character)
        } catch {
            lspLog.error("[LSP] Signature help request failed for \(path, privacy: .private(mask: .hash)):\(line):\(character): \(error.localizedDescription)")
            return nil
        }
    }
}

// Repairs, symbol queries and refresh share the manager's single server lifecycle.
// Keeping them in an extension keeps the main lifecycle type within the
// repository's class-size guard without adding another owner.
extension LSPManager {
    func codeActions(path: String, line: Int, character: Int, diagnostics: [DiagnosticEntry]) async -> [LSPCodeAction] {
        let ext = fileExtension(path)
        await ensureServer(forExtension: ext, sourcePath: path)
        if ext != "harn" {
            await ensureRuleEngineServer()
        }
        let uri = "file://\(path)"

        // Convert DiagnosticEntry to LSPDiagnostic for the request.
        // Forwards the Harn metadata so harn-lsp can match the outgoing
        // code action back to the originating diagnostic.
        let lspDiags = diagnostics.map { d in
            LSPDiagnostic(
                range: LSPRange(
                    start: LSPPosition(line: d.line, character: d.startCharacter),
                    end: LSPPosition(line: d.line, character: d.endCharacter)
                ),
                severity: d.severity.rawValue,
                message: d.message,
                source: d.source,
                code: d.code,
                repairId: d.repairId,
                safety: d.safety
            )
        }

        let range = LSPRange(
            start: LSPPosition(line: line, character: character),
            end: LSPPosition(line: line, character: character)
        )

        await sendWaitingText(of: path)
        var actions: [LSPCodeAction] = []
        if let entry = primaryClientEntry(forExtension: ext, sourcePath: path) {
            do {
                actions.append(contentsOf: try await entry.client.codeActions(uri: uri, range: range, diagnostics: lspDiags))
            } catch {
                lspLog.error("[LSP] Code actions request failed for \(entry.id, privacy: .public) \(path, privacy: .private(mask: .hash)):\(line):\(character): \(error.localizedDescription)")
            }
        }
        if diagnostics.contains(where: { $0.source == "harn-rules" }),
           let entry = ruleEngineClientEntry(forExtension: ext) {
            do {
                actions.append(contentsOf: try await entry.client.codeActions(uri: uri, range: range, diagnostics: lspDiags))
            } catch {
                lspLog.error("[LSP] Code actions request failed for \(entry.id, privacy: .public) \(path, privacy: .private(mask: .hash)):\(line):\(character): \(error.localizedDescription)")
            }
        }
        return actions
    }

    /// Resolve a repair-backed code action that has no inline `edit` into the
    /// `WorkspaceEdit` that applies it, via harn-lsp's `harn.applyRepair`
    /// command. Returns `nil` when the server is unavailable, doesn't know the
    /// `repairId`, or produces no edit.
    func resolveRepairEdit(path: String, repairId: String) async -> LSPWorkspaceEdit? {
        let ext = fileExtension(path)
        let uri = "file://\(path)"
        await sendWaitingText(of: path)
        let preferredClients: [(id: String, client: LanguageServerClient)]
        if repairId.hasPrefix("rules/"), let ruleClient = ruleEngineClientEntry(forExtension: ext) {
            preferredClients = [ruleClient] + [primaryClientEntry(forExtension: ext, sourcePath: path)].compactMap { $0 }
        } else {
            preferredClients = [primaryClientEntry(forExtension: ext, sourcePath: path), ruleEngineClientEntry(forExtension: ext)].compactMap { $0 }
        }
        for entry in preferredClients {
            do {
                if let edit = try await entry.client.applyRepair(uri: uri, repairId: repairId) {
                    return edit
                }
            } catch {
                lspLog.error("[LSP] applyRepair failed for \(entry.id, privacy: .public) \(path, privacy: .private(mask: .hash)) repair=\(repairId, privacy: .public): \(error.localizedDescription)")
            }
        }
        return nil
    }
    /// React documents need IDs distinct from plain TypeScript and JavaScript.
    static func languageIdForExtension(_ ext: String) -> String? {
        switch ext {
        case "tsx": return "typescriptreact"
        case "jsx": return "javascriptreact"
        default: return nil
        }
    }

    var activeServers: [String: Bool] {
        var result: [String: Bool] = [:]
        for (id, running) in serverStatus {
            let language = serverSelections[id]?.languageId ?? id
            result[language] = (result[language] ?? false) || running
        }
        return result
    }

    func documentSymbols(path: String) async -> [LSPSymbolInfo] {
        let ext = fileExtension(path)
        await ensureServer(forExtension: ext, sourcePath: path)
        guard let client = client(forExtension: ext, sourcePath: path) else { return [] }
        let uri = "file://\(path)"
        await sendWaitingText(of: path)
        do {
            return try await client.documentSymbols(uri: uri)
        } catch {
            lspLog.error("[LSP] Document symbols request failed for \(path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return []
        }
    }

    func documentSymbolsHierarchical(path: String) async -> [LSPDocumentSymbol] {
        let ext = fileExtension(path)
        await ensureServer(forExtension: ext, sourcePath: path)
        guard let client = client(forExtension: ext, sourcePath: path) else { return [] }
        let uri = "file://\(path)"
        await sendWaitingText(of: path)
        do {
            let symbols = try await client.documentSymbolsHierarchical(uri: uri)
            guard ["ts", "tsx", "mts", "cts"].contains(ext), let text = openDocuments[path]?.content else { return symbols }
            return symbols.namingTypeAliases(in: text)
        } catch {
            lspLog.error("[LSP] Hierarchical document symbols request failed for \(path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return []
        }
    }

    /// Search workspace symbols across all active language servers
    func workspaceSymbols(query: String) async -> [LSPSymbolInfo] {
        for (path, snapshot) in openDocuments where snapshot.isWaiting { await sendWaitingText(of: path) }
        var allSymbols: [LSPSymbolInfo] = []
        for (serverId, client) in servers where serverId != ruleEngineServerId {
            do {
                let symbols = try await client.workspaceSymbols(query: query)
                allSymbols.append(contentsOf: symbols)
            } catch {
                lspLog.error("[LSP] Workspace symbols request failed for query '\(query, privacy: .private(mask: .hash))': \(error.localizedDescription)")
            }
        }
        return allSymbols
    }

    /// Re-open and update a document to trigger LSP diagnostics refresh.
    /// Useful after external edits (e.g., agent tool edits) to get fresh diagnostics.
    func requestDiagnostics(path: String) async {
        let ext = fileExtension(path)
        await ensureServer(forExtension: ext, sourcePath: path)
        if ext != "harn" {
            await ensureRuleEngineServer()
        }
        // The text on screen counts, also when the file on disk differs.
        let openText = editorCounts[path] == nil ? nil : openDocuments[path]?.content
        guard let content = openText ?? readFileContent(path: path) else { return }
        note(content, of: path)
        await sendWaitingText(of: path)
        // The LSP will publish diagnostics asynchronously via the diagnostics handler
    }
}
