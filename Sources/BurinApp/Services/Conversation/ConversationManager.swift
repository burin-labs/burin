//
//  ConversationManager.swift
//  burin
//
//  Orchestrates the agentic LLM loop: send message → stream response → execute tools → repeat
//  Supports multi-provider LLM backends and user-defined rules injection.
//

import BurinCore
import Combine
import Foundation
import SwiftUI

@MainActor
class ConversationManager: ObservableObject {
    /// The UserDefaults instance used for persistence. Tests inject an
    /// isolated suite so parallel runs don't stomp on each other.
    let userDefaults: UserDefaults
    let workspaceTrustResolver: (String) -> WorkspaceTrustLevel

    /// Tree-based conversation model supporting branching (retry creates siblings)
    let tree = ConversationTree()
    /// Session-lived notice deduplication shared by every turn delegate.
    let guidanceNoticeTracker = GuidanceNoticeTracker()

    /// One-shot interceptor for the next chat submission. When set,
    /// `sendMessage` records the user message into the tree (for visual
    /// continuity), invokes the closure with the trimmed prompt text, and
    /// short-circuits — bypassing the normal agent loop. Used by the
    /// "Use chat input" path of `DebugTaskPromptSheet` so the next chat
    /// the user types becomes the debug session's `HARN_TASK`.
    var pendingChatDebugLaunch: ((String) -> Void)?

    /// Linear view of the active conversation path (computed from tree)
    var entries: [ChatEntry] {
        get { tree.activePath().map(\.entry) }
        set {
            // Legacy setter: rebuild tree from flat array (used by history restore)
            tree.clear()
            for entry in newValue {
                tree.append(entry: entry, parentId: nil)
            }
        }
    }

    let runtimeState = ConversationRuntimeState()
    let reviewState = ConversationReviewState()
    let attachmentState = ConversationAttachmentState()
    let questionState = ConversationQuestionState()
    let taskState = BackgroundTaskStore()
    /// Cross-surface approval queue (issue #1286). The Harn host server
    /// and the IDE delegate both enqueue requests here; the approval
    /// sheet observes pending entries via `approvalObserver`.
    let approvalQueue = ApprovalQueue()
    lazy var approvalObserver = ApprovalQueueObserver(queue: approvalQueue)
    /// Raises a "Waiting for your input" system notification when a pending
    /// approval or agent question appears (opt-in; honors the shared config).
    lazy var needsInputNotifier = NeedsInputNotifier(
        approvalObserver: approvalObserver,
        questionState: questionState,
        projectRoot: { [weak self] in self?.projectRoot ?? "" }
    )
    /// Canonical tool-call transcript. Phase B7 (#346): the agent sidebar reads
    /// from this store instead of the legacy `ChatEntry` path for real Harn tool calls.
    let transcriptStore = TranscriptStore()
    let sessionInputs = SessionInputsController()

    var isProcessing: Bool {
        get { runtimeState.isProcessing }
        set {
            runtimeState.isProcessing = newValue
            if !newValue {
                runtimeState.activeExecutionState = nil
                runDeferredSessionGoalCommands()
            }
        }
    }
    /// `/goal set` and `/goal clear` typed while a turn holds the session's run,
    /// in order. They are written once the turn ends.
    var deferredSessionGoalCommands: [SessionGoalCommand] = []
    /// The latest goal written for each goal id, finished or not. A deletion waits for it.
    static var sessionGoalWrites: [String: Task<Void, Never>] = [:]
    /// Runs one goal command in Harn and returns its answer.
    var sessionGoalRun = ConversationManager.runSessionGoal

    var canSteerActiveRun: Bool {
        guard isProcessing else { return false }
        if let destination = runtimeState.activeExecutionState {
            return destination == .local
        }
        return activeLocalAgentSession != nil
    }

    var estimatedTokensUsed: Int {
        get { runtimeState.estimatedTokensUsed }
        set { runtimeState.estimatedTokensUsed = newValue }
    }
    /// Context window usage as a percentage (0.0–1.0) for the currently selected model
    var contextUsagePercent: Double {
        get { runtimeState.contextUsagePercent }
        set { runtimeState.contextUsagePercent = newValue }
    }
    var isPlanMode: Bool { chatMode == .plan }
    @Published var pendingTurnRewindPreview: TurnRewindPreview?
    var isApplyingTurnRewind = false
    /// Tests substitute Harn's checkpoint calls; nil runs them through the runtime.
    var workspaceCheckpointRunner: WorkspaceCheckpointRunner?
    var turnRewindRunner: TurnRewindRunner?
    /// The config file holding the rewind preview choice; tests point it elsewhere.
    var rewindSettingsPath = BurinPlatformPaths.burinFile("config.json")
    var pendingPlannerQuestion: PendingPlannerQuestion? {
        get { questionState.pending }
        set { objectWillChange.send(); questionState.pending = newValue }
    }
    var agentProgress: AgentProgress? {
        get { runtimeState.agentProgress }
        set { runtimeState.agentProgress = newValue }
    }

    var pipelineTrace: PipelineTrace? {
        get { runtimeState.pipelineTrace }
        set { runtimeState.pipelineTrace = newValue }
    }
    var pipelineRunUsage: PipelineRunUsage? {
        get { runtimeState.pipelineRunUsage }
        set { runtimeState.pipelineRunUsage = newValue }
    }
    /// Latest end-of-turn sitrep result from `agent/sitrep`. Set by
    /// `IDEAgentDelegate.agentDidComplete(...)` after the agent loop
    /// returns; consumed by views that render the muted 3-line
    /// CURRENT STATE / WORK DONE / NEXT ACTION card.
    var sitrepCard: SitrepCard? {
        get { runtimeState.sitrepCard }
        set { runtimeState.sitrepCard = newValue }
    }
    @Published var activeSessionGoal: ActiveSessionGoal?
    var currentRunRecordPath: String?
    /// ACP session id reported by the active Harn VM. Side-chat forks use
    /// this while the parent VM is still alive; persisted transcripts fall
    /// back to a fresh session seeded from visible context.
    var currentACPSessionId: String?
    /// Canonical session represented by this pane, independent of the global
    /// history picker and of whether its VM is currently running.
    var representedSessionID: String?
    /// A chat whose next read replaces the partial transcript shown here.
    var chatToShowWhole: UUID?
    /// Which chat this pane shows. New each time it shows another one, also when
    /// neither has a session or a saved row yet.
    var draftConversationID = UUID()
    /// The saved chat this pane shows: restored here, or created for it. None
    /// while it is blank, whatever chat is selected. Read `savedChatID` instead,
    /// which also covers side chats.
    var savedConversationID: UUID?
    var conversationLogID: String?
    /// Canonical journal ownership survives an explicit working-directory reanchor.
    var companionStoreRoot: String?
    var executionGeneration = UUID()
    var activeExecutionRequestIDs = Set<UUID>()
    var pendingCompanionAdmissions: [UUID: CompanionSubmissionRequest.PendingAdmission] = [:]
    var currentHarnRegistrySessionId: UUID?
    var pendingSideChatFork: HarnSessionForkRequest?
    var pendingSideChatParentRegistryId: String?
    var pendingSideChatForkEventIndex: Int?
    var pendingHandoffReminders: [ReminderSpec] = []
    @Published var pendingReminderSteers: [PendingSteeringReminder] = []
    var usesChatHistorySessionGoal = true
    /// Model used by the currently loaded or active transcript.
    /// Nil means the current conversation has not yet been hydrated.
    private(set) var currentConversationModelId: String?
    /// Whether the next run should request a transcript compact pass for model window changes.
    private(set) var requestModelWindowCompaction: Bool = false
    var pendingManualCompactionPolicy: ManualCompactionPolicy?
    var titledConversationIDs: Set<UUID> = []

    /// Settings > Developer > Debug mode. Reveals agent-facing content (internal
    /// pipeline steps, reminders injected into the model's context, skill
    /// catalog state) that a person never needs to act on.
    nonisolated static let debugModeDefaultsKey = "burin_debugMode"

    /// Debug mode — shows internal pipeline steps in the agent sidebar
    var debugMode: Bool {
        userDefaults.bool(forKey: Self.debugModeDefaultsKey)
    }

    /// Whether to show the unified diff review sheet after agent edits
    var showDiffReview: Bool {
        get { reviewState.showDiffReview }
        set { reviewState.showDiffReview = newValue }
    }

    var plannerQuestionContinuation: CheckedContinuation<String?, Never>?

    func requestPlannerQuestion(_ question: String, type: String, options: [String] = [], multiple: Bool = false) async -> String? {
        await withCheckedContinuation { continuation in
            let request = AgentQuestionRequest(question: question, type: type, options: options, multiple: multiple)
            var entry = ChatEntry(kind: .plannerQuestion, text: question, toolName: type)
            entry.toolInputJson = (try? JSONEncoder().encode(request)).flatMap { String(data: $0, encoding: .utf8) }
            entry.origin = .system
            entry.stream = .conversation
            let entryID = tree.append(entry: entry, parentId: nil)
            pendingPlannerQuestion = PendingPlannerQuestion(id: entryID, request: request)
            plannerQuestionContinuation = continuation
            requestNotebookMilestone()
        }
    }

    func submitPlannerAnswer(entryID: UUID, answer: String?) {
        guard pendingPlannerQuestion?.id == entryID else { return }
        pendingPlannerQuestion = nil
        let trimmed = answer?.trimmingCharacters(in: .whitespacesAndNewlines)
        tree.updateEntry(id: entryID) { entry in
            entry.toolResult = trimmed?.isEmpty == false ? trimmed : "Skipped: whatever you think"
        }
        plannerQuestionContinuation?.resume(returning: trimmed?.isEmpty == false ? trimmed : "whatever you think")
        plannerQuestionContinuation = nil
    }

    /// Called by the UI when the user answers an onboarding question.
    func submitOnboardingAnswer(questionIndex: Int, answer: String) {
        guard questionIndex < pendingOnboardingQuestions.count else { return }
        let question = pendingOnboardingQuestions[questionIndex]
        let onboarding = CodebaseOnboarding(projectRoot: projectRoot)
        onboarding.saveAnswer(question: question, answer: answer)
    }

    /// Called when the user dismisses the onboarding banner.
    func dismissOnboardingBanner() {
        showOnboardingBanner = false
        pendingOnboardingQuestions = []
    }

    /// Current chat mode — controls tool availability and system prompt behavior
    @Published var chatMode: ChatMode = .agent
    var acceptedAssistantTurn: AcceptedAssistantTurn?
    var pendingPlanApproval = false
    /// The plan the next turn carries as typed pipeline input.
    var pendingPlanHandoff: PlanHandoff?
    /// The action label the next turn's bubble shows instead of its full prompt.
    var pendingDisplayText: String?

    /// Whether project/user SKILL.md entries are exposed to Harn's automatic
    /// activation path for future turns in this conversation. Manually loaded
    /// skills stay pinned separately in `loadedSkillPrompts`.
    @Published var projectSkillsEnabled: Bool = true

    /// Optional autonomous persona invocation selected from the manager UI
    /// or the sidebar picker. When set, the next agent run uses the persona's
    /// dedicated pipeline and scoped pipeline input instead of the generic
    /// chat-mode route.
    @Published var pendingPersonaInvocation: AgentPersonaInvocation?

    /// Manager facade over the persona catalog / installer / cloud client /
    /// fixture runner. Lazily initialized so the projectRoot closure captures
    /// `self.projectRoot` even before `configure(...)` runs.
    private(set) lazy var personaManager: PersonaManager = PersonaManager(
        projectRoot: { [weak self] in
            let root = self?.projectRoot ?? ""
            return root.isEmpty ? nil : root
        }
    )

    /// Cached snapshot of bundled + installed personas, refreshed when the
    /// manager UI opens or after an install/uninstall. Used by the
    /// AgentMode header and LLMPanel sidebar to render their picker rows.
    @Published private(set) var availablePersonas: [PersonaManifest] = []
    private var baseAvailablePersonas: [PersonaManifest] = []
    private var repoAgentDefinitions: [RepoAgentDefinition] = []
    private let repoAgentCatalog = RepoAgentCatalog()
    private var repoAgentWatcher: FileSystemWatcher?
    private var lastRepoAgentDiagnosticPaths: Set<String> = []
    private static let repoAgentDiagnosticSource = "Burin agents"

    /// Drives presentation of the persona-manager sheet from the AgentMode
    /// header. Bound to a SwiftUI `.sheet`.
    @Published var showPersonaManagerSheet: Bool = false

    func refreshAvailablePersonas() {
        let trustLevel = workspaceTrustResolver(projectRoot)
        baseAvailablePersonas = personaManager.loadLocalSnapshot(workspaceTrust: trustLevel).personas
        refreshRepoAgents()
        publishAvailablePersonas()
    }

    private func refreshRepoAgents() {
        guard !projectRoot.isEmpty else {
            repoAgentDefinitions = []
            clearRepoAgentDiagnostics()
            return
        }
        let snapshot = repoAgentCatalog.load(
            projectRoot: projectRoot,
            workspaceTrust: workspaceTrustResolver(projectRoot)
        )
        repoAgentDefinitions = snapshot.definitions
        updateRepoAgentDiagnostics(snapshot.validationIssues)
    }

    private func publishAvailablePersonas() {
        let scopedRepoAgents = repoAgentDefinitions
            .filter { $0.isScoped(to: activeFilePath, projectRoot: projectRoot) }
            .map { $0.asPersonaManifest() }
        var seen = Set<String>()
        let personas = (baseAvailablePersonas + scopedRepoAgents).filter { manifest in
            seen.insert(manifest.id).inserted
        }
        // Runs on every file switch, and publishing redraws the assistant.
        if personas != availablePersonas { availablePersonas = personas }
    }

    private func updateRepoAgentDiagnostics(_ issues: [RepoAgentValidationIssue]) {
        let currentPaths = Set(issues.map(\.path))
        for path in lastRepoAgentDiagnosticPaths.subtracting(currentPaths) {
            clearRepoAgentDiagnostics(forFile: path)
        }
        for issue in issues {
            replaceRepoAgentDiagnostics(forFile: issue.path, entries: [
                DiagnosticEntry(
                    filePath: issue.path,
                    line: issue.line,
                    startCharacter: issue.startCharacter,
                    endCharacter: issue.endCharacter,
                    message: issue.message,
                    severity: .warning,
                    source: Self.repoAgentDiagnosticSource
                )
            ])
        }
        lastRepoAgentDiagnosticPaths = currentPaths
    }

    private func clearRepoAgentDiagnostics() {
        for path in lastRepoAgentDiagnosticPaths {
            clearRepoAgentDiagnostics(forFile: path)
        }
        lastRepoAgentDiagnosticPaths.removeAll()
    }

    private func replaceRepoAgentDiagnostics(forFile path: String, entries: [DiagnosticEntry]) {
        let others = DiagnosticsManager.shared.diagnostics(forFile: path)
            .filter { $0.source != Self.repoAgentDiagnosticSource }
        DiagnosticsManager.shared.updateDiagnostics(forFile: path, entries: others + entries)
    }

    private func clearRepoAgentDiagnostics(forFile path: String) {
        let remaining = DiagnosticsManager.shared.diagnostics(forFile: path)
            .filter { $0.source != Self.repoAgentDiagnosticSource }
        if remaining.isEmpty {
            DiagnosticsManager.shared.clearDiagnostics(forFile: path)
        } else {
            DiagnosticsManager.shared.updateDiagnostics(forFile: path, entries: remaining)
        }
    }

    func startRepoAgentWatcher() {
        repoAgentWatcher?.stop()
        repoAgentWatcher = nil
        guard !projectRoot.isEmpty else { return }
        var excluded = FileSystemWatcher.defaultExcludedDirs
        excluded.remove(".burin")
        let watcher = FileSystemWatcher(path: projectRoot, excludedDirs: excluded, debounceInterval: 0.35)
        watcher.onChange = { [weak self] paths in
            guard paths.contains(where: ConversationManager.isRepoAgentPath) else { return }
            Task { @MainActor [weak self] in
                self?.refreshAvailablePersonas()
            }
        }
        watcher.start()
        repoAgentWatcher = watcher
    }

    nonisolated static func isRepoAgentPath(_ path: String) -> Bool {
        path.contains("/.burin/agents/")
            || path.hasSuffix("/.burin/agents")
            || path.contains("/.claude/agents/")
            || path.contains("/.github/agents/")
    }

    /// Whether the current agent loop has been asked to stop
    var isCancelling: Bool {
        get { runtimeState.isCancelling }
        set { runtimeState.isCancelling = newValue }
    }

    /// Task handle for the current agent loop (for cancellation)
    var agentTask: Task<Void, Never>?

    /// Active Harn VM bridge (for cancellation — terminates the subprocess)
    var activeVMBridge: HarnVMBridge?
    var notebookMilestoneTask: Task<HarnSessionRecapSnapshot?, Never>?
    var monitorDelivery: ConversationMonitorDelivery?
    var monitorDeliveryTask: Task<Void, Never>?
    let workspaceRuntime = HarnWorkspaceRuntime()
    var activeVMGeneration: UUID?
    var activeLocalAgentSession: ActiveLocalAgentSessionHandle?
    var activeLocalAgentAttachTask: Task<Void, Never>?
    var activeLocalAgentStream: HarnAgentsTaskStreamBridge?
    var activeLocalAgentHostServer: HarnHostServer?
    var activeLocalAgentTaskMonitor: Task<Void, Never>?

    /// Set when the Harn pipeline explicitly publishes a final result.
    var pipelineDidSetResult: Bool = false
    /// Final result text published through `host.runtime.set_result`.
    var pipelineResultText: String?

    /// When retrying, new nodes are appended as children of this parent (creating a sibling branch)
    var currentRetryParentId: UUID?

    /// Internal for testability (accessed via @testable import in tests)
    var messageHistory: [[String: Any]] = []
    var provider: LLMProviderInfo?
    var ollamaPreflightClient: OllamaPreflightClient = .live
    var toolExecutor: ToolExecutor?
    var siblingProjectIndexService = SiblingProjectIndexService.shared
    let workspaceSideEffectsEnabled: Bool
    @Published var workspace: Workspace?
    @Published var openingWorkspace: Workspace?
    @Published var deferredProjectPromptID: UUID?
    @Published var pendingSystemIntegrationAction: PendingSystemIntegrationAction?
    var readyProjectPrompt: ReadyProjectPrompt?
    var projectRoot: String = ""

    /// The file currently open in the editor, updated by ContentView
    var activeFilePath: String? {
        didSet {
            if activeFilePath != oldValue {
                publishAvailablePersonas()
            }
        }
    }

    /// Worktree context, set by ContentView when project root is a linked worktree
    var worktreeInfo: WorktreeContext?
    var activeCanvasContext: CanvasAgentContext?
    @Published var worktreePerPane: Bool {
        didSet { userDefaults.set(worktreePerPane, forKey: "burin_worktreePerPane") }
    }

    /// Stores the last set of file changes for undo support
    var lastEditBatch: [FileEditRecord] = []
    /// Stores undone edits so /redo can re-apply them
    var undoneEditBatch: [FileEditRecord] = []

    /// User-defined rules injected into the system prompt (from Settings)
    @Published var userRules: String = "" {
        didSet { userDefaults.set(userRules, forKey: "burin_userRules") }
    }

    /// Whether the onboarding questions banner should be shown
    @Published var showOnboardingBanner: Bool = false
    /// Onboarding questions generated for this project
    var pendingOnboardingQuestions: [OnboardingQuestion] = []

    func updateProviderInfo() {
        let registry = ModelRegistry.shared
        let model = registry.selectedModel
        self.provider = LLMProviderInfo(
            providerName: model.provider.rawValue,
            modelId: model.id
        )
    }

    var isConfigured: Bool {
        provider != nil
    }

    /// Whether a project is currently open
    var hasProjectOpen: Bool {
        !projectRoot.isEmpty
    }

    // MARK: - Model Context Tracking

    func markSelectedModel(_ modelId: String, hasExistingConversation: Bool) {
        if currentConversationModelId != modelId {
            currentConversationModelId = modelId
            requestModelWindowCompaction = hasExistingConversation
        }
    }

    func clearConversationModelState() {
        currentConversationModelId = nil
        requestModelWindowCompaction = false
        pendingManualCompactionPolicy = nil
    }

    func requestModelWindowCompactionOnNextTurn() {
        requestModelWindowCompaction = true
    }

    func consumeModelWindowCompactionRequest() -> Bool {
        let requested = requestModelWindowCompaction
        requestModelWindowCompaction = false
        return requested
    }

    /// Attached images to include with the next message (base64 PNG data)
    var pendingImages: [Data] {
        get { attachmentState.pendingImages }
        set { attachmentState.pendingImages = newValue }
    }

    var pendingPromptImageContent: [HarnValue] {
        get { attachmentState.pendingPromptImageContent }
        set { attachmentState.pendingPromptImageContent = newValue }
    }

    /// Attached MCP resource content to prefix to the next message
    var pendingResourceContent: String? {
        get { attachmentState.pendingResourceContent }
        set { attachmentState.pendingResourceContent = newValue }
    }

    /// Set by `startTurn`; answered once when prompt hooks admit or block it.
    var pendingTurnAdmission: ((Bool) -> Void)?
    var pendingUserMessageID: UUID?
    var pendingCanonicalAcceptance: (id: UUID, callback: (Bool) -> Void)?

    func completeCanonicalAcceptance(messageID: UUID, accepted: Bool) {
        guard pendingCanonicalAcceptance?.id == messageID else { return }
        let callback = pendingCanonicalAcceptance?.callback
        pendingCanonicalAcceptance = nil
        callback?(accepted)
    }

    /// True from a send's start until its prompt hooks admit or block it.
    /// Sends and `startTurn` refuse during that window.
    @Published var admittingTurn = false

    var pendingPromptContentBlocks: [HarnValue] {
        get { attachmentState.pendingPromptContentBlocks }
        set { attachmentState.pendingPromptContentBlocks = newValue }
    }

    /// Skill ids manually loaded for the current conversation.
    var loadedSkillNames: [String] = []

    /// Rendered skill bodies that should be prefixed onto every future
    /// user turn in this conversation.
    var loadedSkillPrompts: [String] {
        get { attachmentState.loadedSkillPrompts }
        set { attachmentState.loadedSkillPrompts = newValue }
    }

    private var treeCancellable: AnyCancellable?
    /// The project this conversation belongs to, set when a project is opened
    /// here. Working in another folder for a while does not change it.
    private(set) var project = ProjectServices() {
        didSet {
            guard project !== oldValue else { return }
            if isInWindow {
                project.windowOpened(ObjectIdentifier(self))
                oldValue.windowClosed(ObjectIdentifier(self))
            }
            followProject()
        }
    }
    /// The saved chats of this conversation's project.
    var chatHistory: ChatHistoryService { project.chatHistory }
    /// Whether an editor window shows this conversation as its own.
    var isInWindow = false {
        didSet {
            guard isInWindow != oldValue else { return }
            let window = ObjectIdentifier(self)
            guard isInWindow else { return project.windowClosed(window) }
            project.windowOpened(window)
            if let root = project.projectRoot { openProject(root) }
        }
    }
    private var projectCancellables: Set<AnyCancellable> = []
    private var trustCancellable: AnyCancellable?
    /// What the running reply was told about its folder.
    var replyTrust: ReplyTrust?
    // The observer tokens below are `nonisolated(unsafe)`: they are written
    // only on the main actor and also read in `deinit`, which has exclusive
    // access to the dying instance.
    /// Observer token for `.workerControlIntent` notifications posted by the
    /// Background Tasks sidebar. Held on the manager so we can tear it down
    /// on deinit and re-register without leaking.
    nonisolated(unsafe) var workerControlObserverToken: NSObjectProtocol?
    /// Observer token for resume/cancel controls on suspended subagent
    /// transcript rows.
    nonisolated(unsafe) var subagentLifecycleControlObserverToken: NSObjectProtocol?
    /// Observer token for settlement-agent drain decision controls.
    nonisolated(unsafe) var drainDecisionControlObserverToken: NSObjectProtocol?
    /// Observer token for `.handDayPlanToAgent` posted by the Day Plan
    /// panel's "Hand to agent" button.
    nonisolated(unsafe) var dayPlanHandoffObserverToken: NSObjectProtocol?
    /// Observer token for panel-originated edits to an active Day Plan.
    nonisolated(unsafe) var dayPlanEditObserverToken: NSObjectProtocol?
    /// Observer token for markdown plan execution hand-off.
    nonisolated(unsafe) var markdownPlanHandoffObserverToken: NSObjectProtocol?
    /// Observer token for edits to an active markdown plan.
    nonisolated(unsafe) var markdownPlanEditObserverToken: NSObjectProtocol?
    /// Observer token for `.reviewWithAI` posted by the GitHub PR detail
    /// view's "Review with AI" button.
    nonisolated(unsafe) var reviewWithAIObserverToken: NSObjectProtocol?
    /// The latest Day Plan handed to this conversation. Kept after the run
    /// completes so reopening the sheet shows the final statuses.
    var activeDayPlan: DayPlan?
    /// Latest editable markdown plan handed to this conversation.
    var activeMarkdownPlan: MarkdownPlanDocument?

    init(
        defaults: UserDefaults = .standard,
        workspaceSideEffectsEnabled: Bool = true,
        workspaceTrustResolver: @escaping (String) -> WorkspaceTrustLevel = {
            WorkspaceTrustStore.effectiveTrustLevel(projectRoot: $0)
        }
    ) {
        self.userDefaults = defaults
        self.workspaceSideEffectsEnabled = workspaceSideEffectsEnabled
        self.workspaceTrustResolver = workspaceTrustResolver
        self.userRules = defaults.string(forKey: "burin_userRules") ?? ""
        self.worktreePerPane = defaults.bool(forKey: "burin_worktreePerPane")
        sessionInputs.onWindowClose = { [weak self] in self?.cancelCurrentOperation() }
        sessionInputs.onReset = { [weak self] inputs in
            guard let attached = self?.activeLocalAgentSession else { return }
            Task { [weak controller = self?.sessionInputs] in
                do {
                    try await attached.client.synchronizeSessionInputs(inputs, sessionID: attached.sessionID)
                } catch {
                    controller?.notice = L10n.SessionInputs.remoteRemovalFailed
                }
            }
        }
        sessionInputs.synchronize = { [weak self] inputs in
            guard let self else { return }
            do {
                if let bridge = self.activeVMBridge {
                    try await bridge.synchronizeSessionInputs(inputs)
                } else if let attached = self.activeLocalAgentSession {
                    try await attached.client.synchronizeSessionInputs(inputs, sessionID: attached.sessionID)
                }
            } catch {
                self.cancelCurrentOperation()
                throw error
            }
        }

        // The window and the assistant pane observe this object, so forward only
        // changes to which rows exist. Streamed text reaches its row directly.
        treeCancellable = tree.structureWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        followProject()

        trustCancellable = FolderTrustWatcher.shared.changes.sink { [weak self] in self?.stopIfTrustWasTakenAway() }

        startObservingWorkerControlIntents()
        startObservingSubagentLifecycleControlIntents()
        startObservingDrainDecisionControlIntents()
        startObservingDayPlanHandoff()
        startObservingDayPlanEdits()
        startObservingMarkdownPlanHandoff()
        startObservingMarkdownPlanEdits()
        startObservingReviewWithAI()
        needsInputNotifier.install()
    }

    // Plain (nonisolated) deinit on purpose: an `isolated`-annotated deinit routes the
    // final release through `swift_task_deinitOnExecutor`, which aborts the
    // process on pre-macOS-26 Swift runtimes when the last release happens in
    // a synchronous context (swiftlang/swift#85663). Everything here is
    // thread-safe: Task/stream cancellation, NotificationCenter observer
    // removal, and hopping to the ApprovalQueue actor.
    deinit {
        notebookMilestoneTask?.cancel()
        monitorDeliveryTask?.cancel()
        activeLocalAgentTaskMonitor?.cancel()
        activeLocalAgentStream?.cancel()
        if let token = workerControlObserverToken {
            NotificationCenter.default.removeObserver(token)
        }
        if let token = subagentLifecycleControlObserverToken {
            NotificationCenter.default.removeObserver(token)
        }
        if let token = drainDecisionControlObserverToken {
            NotificationCenter.default.removeObserver(token)
        }
        if let token = dayPlanHandoffObserverToken {
            NotificationCenter.default.removeObserver(token)
        }
        if let token = dayPlanEditObserverToken {
            NotificationCenter.default.removeObserver(token)
        }
        if let token = markdownPlanHandoffObserverToken {
            NotificationCenter.default.removeObserver(token)
        }
        if let token = markdownPlanEditObserverToken {
            NotificationCenter.default.removeObserver(token)
        }
        if let token = reviewWithAIObserverToken {
            NotificationCenter.default.removeObserver(token)
        }
        // Release any approval continuation still parked when this manager is
        // torn down (e.g. the editor window/pane closed while a tool-approval
        // request was pending). The approval sheet is gone at this point, so
        // nothing else can ever resolve it — capture the actor (not self) so
        // it outlives deinit and drains the queue.
        let queue = approvalQueue
        Task { await queue.clearAll(reason: "Conversation closed") }
    }
}

// MARK: - Opening a project

extension ConversationManager {
    func configure(apiKey: String, projectRoot: String) {
        guard !projectRoot.isEmpty else {
            if !self.projectRoot.isEmpty { clearConversation() }
            openProject("")
            workspace = nil
            self.projectRoot = ""
            taskState.configure(projectRoot: "")
            toolExecutor = nil
            updateProviderInfo()
            return
        }
        configure(apiKey: apiKey, workspace: Workspace(primaryPath: projectRoot))
    }

    func configure(apiKey _: String, workspace: Workspace) {
        if projectRoot != workspace.primary.path { clearConversation() }
        openProject(workspace.primary.path)
        applyWorkspace(workspace, recreateToolExecutor: true)

        if !workspace.primary.path.isEmpty {
            // Check if onboarding questions should be shown (off main thread — git calls block)
            let onboardingRoot = workspace.primary.path
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let onboarding = CodebaseOnboarding(projectRoot: onboardingRoot)
                let existingAnswers = onboarding.loadAnswers()
                guard existingAnswers.isEmpty else { return }
                let questions = onboarding.generateQuestions()
                guard !questions.isEmpty else { return }
                DispatchQueue.main.async {
                    self?.pendingOnboardingQuestions = questions
                    self?.showOnboardingBanner = true
                }
            }
        }

        updateProviderInfo()
    }

    /// Join the project at a folder. The conversation keeps it until it opens another.
    func openProject(_ path: String) {
        guard !chatHistory.isFor(path) || !project.isCurrent else { return }
        project = path.isEmpty ? ProjectServices() : .at(path)
    }

    /// The assistant pane observes this object and reads the chat list through
    /// it, so the list's changes are this object's changes.
    private func followProject() {
        objectWillChange.send()
        projectCancellables = [
            chatHistory.objectWillChange.sink { [weak self] in self?.objectWillChange.send() },
            chatHistory.canonicalTimelineHydrations.sink { [weak self] in self?.applyCanonicalHydration($0) },
            chatHistory.deletions.sink { [weak self] in self?.followDeletion($0) }
        ]
    }
}
