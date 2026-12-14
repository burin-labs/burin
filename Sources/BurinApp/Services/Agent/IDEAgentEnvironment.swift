//
//  IDEAgentEnvironment.swift
//  burin
//
//  AgentEnvironment implementation for the IDE, wrapping ConversationManager state.
//  Enables the Harn pipeline to run within the IDE using the same backbone as CLI.
//

import Foundation
import os
import BurinCore

private let envLog = Logger(subsystem: "com.burin.code", category: "IDEAgentEnv")

final class IDEAgentEnvironment: @preconcurrency AgentEnvironment {
    /// All mutable environment state. The agent loop drives this object from a
    /// background executor (`appendMessage`, the `scanResult` setter, the
    /// maintenance coordinator's `scanResult` updater, `agentRunDidStart`)
    /// while @MainActor setup code (`init(from:)`, `apply(workspace:)`) mutates
    /// it on the main thread. Funneling every field through one `MutexBox`
    /// makes the whole environment genuinely (compiler-checked) `Sendable` —
    /// no class-level `@unchecked`. Side effects that call into `toolExecutor`
    /// or `DirectoryMetadataStore` run *after* the lock is released, per
    /// non-reentrant lock discipline.
    private struct State {
        var projectRoot: String
        var workspace: Workspace?
        var toolExecutor: CoreToolExecutor?
        var provider: LLMProviderInfo?
        var agentMode: AgentMode = .agent
        var hasProjectOpen = true
        var webToolsEnabled = false
        var credentialEnvironment: [String: String] = [:]
        var lspManager: (any LSPRPCManaging)?
        var scanResult: ScanResult?
        var messageHistory: [[String: Any]] = []
        weak var manager: ConversationManager?
        var maintenanceExtraEnvironment: [String: String] = [:]
        var foregroundRunToken: String?
        var foregroundRunProjectRoot: String?
        var maintenanceCoordinator: IncrementalContextMaintenanceCoordinator?
    }
    private let state: MutexBox<State>

    var projectRoot: String { state.withLock { $0.projectRoot } }
    private var workspace: Workspace? {
        get { state.withLock { $0.workspace } }
        set { state.withLock { $0.workspace = newValue } }
    }
    var toolExecutor: CoreToolExecutor? {
        get { state.withLock { $0.toolExecutor } }
        set { state.withLock { $0.toolExecutor = newValue } }
    }
    var provider: LLMProviderInfo? {
        get { state.withLock { $0.provider } }
        set { state.withLock { $0.provider = newValue } }
    }
    var agentMode: AgentMode {
        get { state.withLock { $0.agentMode } }
        set { state.withLock { $0.agentMode = newValue } }
    }
    var hasProjectOpen: Bool {
        get { state.withLock { $0.hasProjectOpen } }
        set { state.withLock { $0.hasProjectOpen = newValue } }
    }
    var webToolsEnabled: Bool {
        get { state.withLock { $0.webToolsEnabled } }
        set { state.withLock { $0.webToolsEnabled = newValue } }
    }
    var credentialEnvironment: [String: String] {
        state.withLock { $0.credentialEnvironment }
    }
    var lspManager: (any LSPRPCManaging)? {
        get { state.withLock { $0.lspManager } }
        set { state.withLock { $0.lspManager = newValue } }
    }
    var scanResult: ScanResult? {
        get { state.withLock { $0.scanResult } }
        set {
            // Mutate state under the lock, then run the tool-executor side
            // effects outside it — callouts must not happen while held.
            state.withLock { $0.scanResult = newValue }
            applyWorkspaceToToolExecutor()
        }
    }
    var messageHistory: [[String: Any]] {
        get { state.withLock { $0.messageHistory } }
        set { state.withLock { $0.messageHistory = newValue } }
    }
    var additionalRoots: [String] {
        let (projectRoot, workspace, scanResult) = state.withLock {
            ($0.projectRoot, $0.workspace, $0.scanResult)
        }
        let normalizedRoot = (projectRoot as NSString).standardizingPath
        if let workspace, workspace.primary.path == normalizedRoot {
            return workspace.toolAdditionalRootPaths
        }
        return DirectoryMetadataStore.inferredProjectRoots(projectRoot: projectRoot, scanResult: scanResult)
            .dropFirst()
            .filter {
                let normalized = ($0 as NSString).standardizingPath
                return !(normalized.hasPrefix(normalizedRoot + "/") || normalized == normalizedRoot)
            }
    }
    var readOnlyAdditionalRoots: [String] {
        let (projectRoot, workspace) = state.withLock { ($0.projectRoot, $0.workspace) }
        let normalizedRoot = (projectRoot as NSString).standardizingPath
        guard let workspace, workspace.primary.path == normalizedRoot else { return [] }
        return workspace.readOnlyAdditionalRootPaths
    }
    private var manager: ConversationManager? {
        get { state.withLock { $0.manager } }
        set { state.withLock { $0.manager = newValue } }
    }
    private var maintenanceExtraEnvironment: [String: String] {
        get { state.withLock { $0.maintenanceExtraEnvironment } }
        set { state.withLock { $0.maintenanceExtraEnvironment = newValue } }
    }
    private var foregroundRunToken: String? {
        get { state.withLock { $0.foregroundRunToken } }
        set { state.withLock { $0.foregroundRunToken = newValue } }
    }
    private var foregroundRunProjectRoot: String? {
        get { state.withLock { $0.foregroundRunProjectRoot } }
        set { state.withLock { $0.foregroundRunProjectRoot = newValue } }
    }
    /// Lazily built and cached; rebuilt by `apply(workspace:)`. Built outside
    /// the lock because `makeMaintenanceCoordinator()` itself reads state.
    private var maintenanceCoordinator: IncrementalContextMaintenanceCoordinator {
        get {
            if let existing = state.withLock({ $0.maintenanceCoordinator }) {
                return existing
            }
            let created = makeMaintenanceCoordinator()
            return state.withLock {
                if let existing = $0.maintenanceCoordinator {
                    return existing
                }
                $0.maintenanceCoordinator = created
                return created
            }
        }
        set { state.withLock { $0.maintenanceCoordinator = newValue } }
    }

    init(projectRoot: String, workspace: Workspace? = nil, toolExecutor: CoreToolExecutor?, provider: LLMProviderInfo?) {
        self.state = MutexBox(initialState: State(
            projectRoot: projectRoot,
            workspace: workspace,
            toolExecutor: toolExecutor,
            provider: provider
        ))
    }

    /// Initialize from a ConversationManager's current state.
    ///
    /// `maintenanceEnvironment` is the provider environment the context
    /// maintenance coordinator runs under. Callers pass the resolution the turn
    /// already made: resolving a second one here would stage the same
    /// credentials again, and staging blocks on the keychain (bc#6609). Callers
    /// with no resolution in hand pass `[:]`, and maintenance runs without a
    /// provider environment exactly as it does when no credential resolves.
    @MainActor
    convenience init(
        from manager: ConversationManager,
        projectRootOverride: String? = nil,
        maintenanceEnvironment: [String: String] = [:]
    ) {
        let projectRoot = projectRootOverride ?? manager.projectRoot
        let workspace = projectRootOverride == nil ? manager.workspace : nil
        self.init(
            projectRoot: projectRoot,
            workspace: workspace,
            toolExecutor: manager.toolExecutor,
            provider: manager.provider
        )
        self.manager = manager
        self.hasProjectOpen = manager.hasProjectOpen
        self.messageHistory = manager.messageHistory
        self.maintenanceExtraEnvironment = maintenanceEnvironment
        state.withLock { $0.credentialEnvironment = SecretsManager.shared.loadedDotEnv() }
        self.webToolsEnabled = SettingsRegistry.bool(for: SettingsRegistry.enableWebTools)
        self.applyWorkspaceToToolExecutor()

        refreshLSPManager(projectRoot: projectRoot)
    }

    @MainActor
    func apply(workspace: Workspace, toolExecutor: CoreToolExecutor? = nil) {
        let workspaceChanged = self.workspace?.allRootPaths != workspace.allRootPaths
        let runActive = foregroundRunToken != nil
        state.withLock { $0.projectRoot = workspace.primary.path }
        self.workspace = workspace
        if workspaceChanged {
            scanResult = nil
        }
        if let toolExecutor {
            self.toolExecutor = toolExecutor
        }
        applyWorkspaceToToolExecutor()
        refreshLSPManager(projectRoot: workspace.primary.path)
        maintenanceCoordinator = makeMaintenanceCoordinator()
        if runActive {
            maintenanceCoordinator.agentRunDidStart()
        }
    }

    @MainActor
    private func refreshLSPManager(projectRoot: String) {
        let hasLiveUIServer = LSPManager.shared.activeServers.values.contains(true)
        guard hasLiveUIServer else {
            lspManager = nil
            return
        }
        lspManager = CoreLSPManager(
            projectRoot: projectRoot,
            additionalRoots: additionalRoots
        )
    }

    private func makeMaintenanceCoordinator() -> IncrementalContextMaintenanceCoordinator {
        IncrementalContextMaintenanceCoordinator(
            projectRoot: projectRoot,
            extraEnvironment: maintenanceExtraEnvironment,
            scanResultProvider: { [weak self] in self?.scanResult },
            scanResultUpdater: { [weak self] in self?.scanResult = $0 },
            churnGroundedEnrichmentEnabled: IncrementalContextMaintenanceCoordinator
                .resolvedChurnGroundedEnrichmentEnabled()
        )
    }

    private func applyWorkspaceToToolExecutor() {
        toolExecutor?.applyWorkspace(
            projectRoot: projectRoot,
            additionalRoots: additionalRoots,
            readOnlyAdditionalRoots: readOnlyAdditionalRoots
        )
    }

    func executeHook(_ request: HookExecutionRequest) async -> HookExecutionResponse {
        await HooksService.shared.executeHook(request)
    }

    func userReminderRulesSnapshot() async -> ReminderRulesSnapshot {
        await MainActor.run {
            HooksService.shared.userReminderRulesSnapshot()
        }
    }

    func validateFiles(_ paths: [String]) async -> [String] {
        let root = projectRoot
        let uniquePaths = Set(paths)
        let resolvedPaths = uniquePaths.map { path in
            path.hasPrefix("/") ? path : (root as NSString).appendingPathComponent(path)
        }

        // Request diagnostics from LSP (MainActor-isolated)
        await MainActor.run {
            for resolvedPath in resolvedPaths {
                Task { await LSPManager.shared.requestDiagnostics(path: resolvedPath) }
            }
        }
        try? await Task.sleep(nanoseconds: 500_000_000)

        // Collect errors (MainActor-isolated)
        let errors: [String] = await MainActor.run {
            var result: [String] = []
            for (originalPath, resolvedPath) in zip(uniquePaths, resolvedPaths) {
                let diagnostics = DiagnosticsManager.shared.diagnostics(forFile: resolvedPath)
                let fileErrors = diagnostics.filter { $0.severity == .error }
                for error in fileErrors.prefix(3) {
                    let fileName = URL(fileURLWithPath: originalPath).lastPathComponent
                    result.append("\(fileName):\(error.line + 1): \(error.message)")
                }
            }
            return result
        }
        return errors
    }

    func formatFiles(_ paths: [String]) async {
        let root = projectRoot
        await MainActor.run {
            let formatter = FormatterService.shared
            guard formatter.formatOnSave else { return }
            for filePath in Set(paths) {
                let resolvedPath = filePath.hasPrefix("/")
                    ? filePath
                    : (root as NSString).appendingPathComponent(filePath)
                let langId = LanguageRegistry.shared.language(forPath: resolvedPath)?.id
                    ?? URL(fileURLWithPath: resolvedPath).pathExtension
                Task {
                    do {
                        _ = try await formatter.format(filePath: resolvedPath, languageId: langId)
                    } catch {
                        envLog.warning("Format failed for \(filePath): \(error.localizedDescription)")
                    }
                }
            }
        }
    }

    func notifyFilesChanged(_ paths: [String]) {
        maintenanceCoordinator.enqueue(paths: paths, origin: "ide_agent")
        let absolutePaths = paths.map { path in
            path.hasPrefix("/") ? path : (projectRoot as NSString).appendingPathComponent(path)
        }
        NotificationCenter.default.post(
            name: .agentFilesChanged,
            object: nil,
            userInfo: ["files": absolutePaths]
        )
    }

    func appendMessage(_ message: [String: Any]) {
        state.withLock { $0.messageHistory.append(message) }
    }

    func replaceMessage(at index: Int, with message: [String: Any]) {
        state.withLock { current in
            guard index >= 0 && index < current.messageHistory.count else { return }
            current.messageHistory[index] = message
        }
    }

    @MainActor
    func compressHistoryIfNeeded() {
        manager?.compressHistoryIfNeeded()
    }

    func agentRunDidStart() {
        if foregroundRunToken == nil {
            let root = projectRoot
            foregroundRunProjectRoot = root
            foregroundRunToken = ProjectForegroundActivity.beginRun(projectRoot: root)
        }
        maintenanceCoordinator.agentRunDidStart()
        Task { @MainActor in
            CostTracker.shared.beginAgentRun()
        }
    }

    func agentRunDidStep() {
        Task { @MainActor in
            CostTracker.shared.incrementRunStep()
        }
    }

    func agentRunDidFinish() {
        ProjectForegroundActivity.endRun(
            projectRoot: foregroundRunProjectRoot ?? projectRoot,
            token: foregroundRunToken
        )
        foregroundRunToken = nil
        foregroundRunProjectRoot = nil
        maintenanceCoordinator.agentRunDidFinish()
    }
}
