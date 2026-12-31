//
//  LLMPanelView.swift
//  burin
//
//  Right pane: Agentic AI assistant with streaming responses, thinking steps,
//  collapsible tool call visualization, and conversation tab management.
//

import SwiftUI
import BurinCore

// MARK: - LLM Panel View

private struct LLMPanelModeChipButton: View {
    let mode: ChatMode
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: mode.icon)
                    .font(.burin(BurinFontSize.label, weight: .medium))
                Text(mode.displayName)
                    .font(AgentTypography.font(11, weight: .semibold, minimum: 10))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundColor(isSelected ? mode.accentColor : .secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
            .background(isSelected ? mode.accentColor.opacity(0.14) : isHovering ? BurinColors.hoverFill : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous))
        }
        .buttonStyle(.plain)
        .plainButtonHover()
        .help(mode.description)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { isHovering = $0 }
    }
}

struct LLMPanelHitlPendingBanner: View {
    let count: Int
    let action: () -> Void

    private var displayCount: String {
        L10n.PendingRequests.badge(count)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "person.badge.key")
                    .font(.burin(BurinFontSize.label, weight: .medium))
                Text("\(displayCount)")
                    .font(.burin(BurinFontSize.label, weight: .semibold))
            }
            .foregroundColor(BurinColors.accent)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(BurinColors.accentWash)
            .continuousCornerRadius(BurinCornerRadius.sm)
        }
        .buttonStyle(.plain)
        .plainButtonHover()
        .help(L10n.PendingRequests.label(count))
        .accessibilityLabel(L10n.PendingRequests.label(count))
        .accessibilityHint("Open requests")
    }
}

struct PendingDispatcherChoice: Identifiable {
    let id = UUID()
    let message: String
    let images: [Data]
    let decision: DispatcherRoutingDecision
}

struct LLMPanelView: View {
    @ObservedObject var conversation: ConversationManager
    @ObservedObject var runtime: ConversationRuntimeState
    @ObservedObject var transcriptStore: TranscriptStore
    @ObservedObject var attachments: ConversationAttachmentState
    @ObservedObject var harnSidebarStore: HarnOrchestratorSidebarStore
    @ObservedObject var approvalObserver: ApprovalQueueObserver
    @StateObject var paneWorkspace: AgentPaneWorkspace
    @StateObject var agentFollowState: AgentFollowState
    @StateObject var modelRegistry = ModelRegistry.shared
    @StateObject var sessionReadiness = BurinSessionReadiness.shared
    @State private var hostedProviderNotice: String?
    @StateObject var secrets = SecretsManager.shared
    @StateObject var costTracker = CostTracker.shared
    @StateObject var testbenchRunSettings = TestbenchRunSettingsStore.shared
    @StateObject var composer = ComposerState()
    @StateObject var voiceDictation = VoiceDictationService()
    // Seed from the last known value so Ollama models don't flash as "locked" on first open
    // before the async probe completes. Nil only when we've never successfully probed.
    @State var ollamaAvailable: Bool? = UserDefaults.standard.object(forKey: "burin_ollamaAvailable") as? Bool
    @State var llamacppAvailable: Bool? = UserDefaults.standard.object(forKey: "burin_llamacppAvailable") as? Bool
    @State var llamacppModels: [String] = []
    /// A "Start local server" press is in flight; the banner shows progress
    /// instead of the not-running notice until the probe answers.
    @State var llamacppStartInProgress = false
    /// Why the last "Start local server" press did not end with a ready
    /// server. Cleared on the next press.
    @State var llamacppStartProblem: LocalRuntimeProblem?
    @FocusState var isInputFocused: Bool

    @StateObject var chatHistory = ChatHistoryService.shared
    @StateObject var sessionInspector = HarnSessionInspector.shared
    @State var attachedImages: [Data] = []   // images to send (PNG data)
    @State var isProcessingAttachment = false
    @State var isTurnRewindPickerPresented = false
    @State var showDelegatedTaskExplorer = false
    @State var isConfirmingClearConversation = false
    @State var dismissedScopeAlertIDs: Set<String> = []
    @State var isPersonasExpanded = false
    @AppStorage("burin_showAgentTestbench") var showAgentTestbench = false
    /// Observed so the header menu and transcript follow the Settings toggle live.
    @AppStorage(ConversationManager.debugModeDefaultsKey) var debugModeEnabled = false
    @AppStorage("burin_showPersonas") var showPersonas = false
    @State var showPersonaManager = false
    @State var pendingDispatcherChoice: PendingDispatcherChoice?
    @State var dispatcherIsRouting = false
    let openHitlInbox: () -> Void
    let openWorkflowInbox: () -> Void
    let showsSideChatWorkspace: Bool
    let showsConversationTabs: Bool
    let paneID: UUID?
    let onPaneFocus: () -> Void
    /// Whether the enclosing workspace has this nested pane focused.
    let isFocusedPane: (() -> Bool)?
    let dispatcherMode: Bool
    let openDispatcherSessionDrawer: (() -> Void)?
    let onCreateTaskFromChat: ((DashboardChatTaskRequest) -> Void)?

    init(
        conversation: ConversationManager,
        harnSidebarStore: HarnOrchestratorSidebarStore,
        openHitlInbox: @escaping () -> Void = {},
        openWorkflowInbox: @escaping () -> Void = {},
        showsSideChatWorkspace: Bool = true,
        showsConversationTabs: Bool = true,
        paneID: UUID? = nil,
        onPaneFocus: @escaping () -> Void = {},
        isFocusedPane: (() -> Bool)? = nil,
        dispatcherMode: Bool = false,
        openDispatcherSessionDrawer: (() -> Void)? = nil,
        onCreateTaskFromChat: ((DashboardChatTaskRequest) -> Void)? = nil
    ) {
        self.conversation = conversation
        self._runtime = ObservedObject(wrappedValue: conversation.runtimeState)
        self._transcriptStore = ObservedObject(wrappedValue: conversation.transcriptStore)
        self._attachments = ObservedObject(wrappedValue: conversation.attachmentState)
        self._harnSidebarStore = ObservedObject(wrappedValue: harnSidebarStore)
        self._approvalObserver = ObservedObject(wrappedValue: conversation.approvalObserver)
        self._paneWorkspace = StateObject(wrappedValue: AgentPaneWorkspace(primaryConversation: conversation))
        self._agentFollowState = StateObject(
            wrappedValue: AgentFollowState(
                projectRoot: conversation.projectRoot,
                defaults: conversation.userDefaults
            )
        )
        self.openHitlInbox = openHitlInbox
        self.openWorkflowInbox = openWorkflowInbox
        self.showsSideChatWorkspace = showsSideChatWorkspace
        self.showsConversationTabs = showsConversationTabs
        self.paneID = paneID
        self.onPaneFocus = onPaneFocus
        self.isFocusedPane = isFocusedPane
        self.dispatcherMode = dispatcherMode
        self.openDispatcherSessionDrawer = openDispatcherSessionDrawer
        self.onCreateTaskFromChat = onCreateTaskFromChat
    }

    /// The draft. Reading it here does not make the pane redraw as it changes;
    /// `ComposerScope` does that for the views that show it.
    var inputText: String {
        get { composer.draft.text }
        nonmutating set { composer.draft.text = newValue }
    }

    var mentionManager: MentionAutocompleteManager { composer.mentions }

    var hasAnyKey: Bool {
        secrets.hasAnthropicKey || secrets.hasOpenAIKey
            || secrets.hasOpenRouterKey || secrets.hasVercelAIGatewayKey || secrets.hasHuggingFaceKey
            || UserDefaults.standard.bool(forKey: "burin_ollamaAvailable")
            || UserDefaults.standard.bool(forKey: "burin_llamacppAvailable")
            || LocalLLMSettings.isConfigured()
    }

    var statusText: String {
        if conversation.isConfigured {
            return modelRegistry.selectedModelStatusName
        } else if hasAnyKey {
            return modelRegistry.selectedModelStatusName
        } else {
            return L10n.LLMPanel.configureAPIKey
        }
    }

    var sessionUsageBadgeText: String? {
        let tokenCount = resolvedTokenCount
        let cost = resolvedDisplayedCost
        var parts: [String] = []
        if tokenCount > 0 {
            parts.append(formatTokenCount(tokenCount))
        }
        if costTracker.showCostInChat, let cost, cost > 0 {
            parts.append(HarnSessionMetadata.formatCost(cost, partial: resolvedCostIsPartial))
        }
        return parts.isEmpty ? nil : parts.metadataJoined()
    }

    var body: some View {
        Group {
            if showsSideChatWorkspace && paneWorkspace.visiblePanes.count > 1 {
                paneWorkspaceBody
            } else {
                panelBody
            }
        }
        .onDrop(of: [.image, .fileURL], isTargeted: nil) { providers in
            handleImageDrop(providers: providers)
        }
        .onAppear {
            deliverReadyProjectPrompt()
            hostedProviderNotice = PrivacyProfileStore.shared.noteConfiguredProviders(projectRoot: conversation.projectRoot)
            // Always probe — Ollama models appear in the picker regardless of the currently
            // selected provider, and the lock badge depends on whether the daemon is reachable.
            if showsSideChatWorkspace {
                paneWorkspace.applyLayoutPreset(paneWorkspace.layoutPreset, makePane: makeBlankPane(index:))
            }
            checkOllamaStatus()
            checkLlamacppStatus()
            testbenchRunSettings.configure(projectRoot: conversation.projectRoot)
            agentFollowState.attach(to: transcriptStore)
            agentFollowState.updateProjectRoot(conversation.projectRoot)
            conversation.refreshSessionGoalBanner()
            if !sessionReadiness.hasEvaluated {
                let root = conversation.projectRoot
                let modelSource = testbenchRunSettings.settings.mode.modelSource
                Task {
                    await sessionReadiness.refresh(
                        projectRoot: root.isEmpty ? nil : root,
                        modelSource: modelSource
                    )
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusAIChatInput)) { notification in
            focusInputIfNotificationTargetsThisPane(notification)
        }
        .onReceive(NotificationCenter.default.publisher(for: .insertPromptLibrarianFragment)) { notification in
            insertPromptLibrarianFragment(notification)
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusAgentPane1)) { _ in focusPane(at: 0) }
        .onReceive(NotificationCenter.default.publisher(for: .focusAgentPane2)) { _ in focusPane(at: 1) }
        .onReceive(NotificationCenter.default.publisher(for: .focusAgentPane3)) { _ in focusPane(at: 2) }
        .onReceive(NotificationCenter.default.publisher(for: .focusAgentPane4)) { _ in focusPane(at: 3) }
        .onReceive(NotificationCenter.default.publisher(for: .exportConversation)) { _ in
            exportConversation()
        }
        .voiceDictationLifecycle(service: voiceDictation, onDraft: applyVoiceDictationDraft)
        .sheet(isPresented: $showDelegatedTaskExplorer) {
            DelegatedTaskExplorerView(
                runRecordPath: activeRunRecordPathForDelegatedTasks,
                projectRoot: conversation.projectRoot,
                liveTrace: runtime.pipelineTrace
            )
        }
        .sheet(isPresented: $showPersonaManager) {
            PersonaManagerView(
                store: PersonaManagerStore(manager: conversation.personaManager),
                projectRootProvider: { [conversation] in
                    let root = conversation.projectRoot
                    return root.isEmpty ? nil : root
                }
            )
        }
        .turnRewindSheets(conversation: conversation, isPickerPresented: $isTurnRewindPickerPresented)
        .approvalSheet(observer: approvalObserver, isEnabled: paneID != nil)
    }

    var panelBody: some View {
        VStack(spacing: 0) {
            panelHeader
                .countingEvaluations(.panel)

            if showsConversationTabs {
                // Keep conversation navigation adjacent to the assistant title,
                // before the row that changes how the assistant responds.
                conversationTabStrip
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(height: 46)
                    .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
                    // The conversation tabs are their own strip: a hairline closes it
                    // so the mode control below reads as a separate control.
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(BurinColors.borderSubtle).frame(height: BurinControlTokens.hairlineWidth)
                    }
            }

            modePicker

            if conversation.chatMode == .agent {
                if showsTestbenchRunModeBar {
                    testbenchRunModeBar
                }

                personasSection
            }

            SessionReadinessBanner(report: sessionReadiness.report)

            if let notice = hostedProviderNotice {
                Text(notice)
                    .font(AgentTypography.font(11, minimum: 10))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
            }

            // Status/error banner
            if !sessionReadiness.report.blockers.contains(where: { $0.check == .modelAccess }),
               let banner = statusBanner {
                HStack(spacing: 8) {
                    Image(systemName: banner.icon)
                        .font(.burin(BurinFontSize.body, weight: .medium))
                        .foregroundColor(banner.color)
                    Text(banner.message)
                        .font(AgentTypography.font(11, minimum: 10))
                        .foregroundColor(banner.color)
                        .lineLimit(2)
                    Spacer()
                    if let action = banner.action {
                        BurinActionButton(title: action.title, isCompact: true, action: action.perform)
                            .accessibilityHint(banner.message)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(banner.color.opacity(0.08))
            }

            if let goal = conversation.activeSessionGoal {
                SessionGoalBannerView(goal: goal)
            }

            TranscriptView(
                transcript: transcriptStore,
                entries: conversation.entries,
                isProcessing: runtime.isProcessing,
                pipelineTrace: runtime.pipelineTrace,
                showsActivityWhileProcessing: false,
                showsWelcome: conversation.entries.isEmpty,
                toolCallExpansion: conversation.runtimeState.toolCallExpansion,
                includeEntry: includePanelTranscriptEntry,
                onTurnCompleted: {
                    if showsConversationTabs || dispatcherMode {
                        saveCurrentConversation()
                    }
                    refreshDispatcherSummaryIfNeeded()
                },
                streamingMessage: conversation.tree.streamingMessage(for:),
                welcomeContent: {
                    WelcomeView(accentColor: conversation.chatMode.accentColor) { prompt, mode in
                        switchMode(to: mode)
                        inputText = prompt
                        isInputFocused = true
                    }
                },
                messageContent: { entry in
                    panelMessageView(entry)
                },
                toolCallGroupContent: { ids, forcesDetail in
                    AgentToolCallGroupView(
                        store: transcriptStore,
                        ids: ids,
                        projectRoot: conversation.projectRoot,
                        expansion: conversation.runtimeState.toolCallExpansion,
                        forceSingleCallDetail: forcesDetail,
                        onApplyCodemodPreview: codemodTranscriptApplyHandler,
                        onRestoreToolCall: { conversation.restoreToolCall($0, mode: $1) },
                        onCancelCommand: { conversation.cancelToolCall(toolCallId: $0, handleID: $1) }
                    )
                },
                compositionRunContent: CompositionRunView.init(run:),
                supervisionEventContent: SupervisionEventView.init(event:),
                handoffEventContent: HandoffEventView.init(event:),
                subagentSuspensionContent: { entry in
                    SubagentSuspensionView(entry: entry)
                },
                channelEmitContent: { entry in
                    ChannelEmitCardView(entry: entry)
                },
                channelMatchContent: { entry in
                    ChannelMatchCardView(entry: entry)
                },
                drainDecisionContent: { entry in
                    DrainDecisionCardView(entry: entry)
                },
                projectionContent: { entry in
                    TranscriptProjectionCardView(entry: entry)
                },
                compactionContent: { entry in
                    TranscriptCompactionCardView(entry: entry)
                },
                reminderContent: { reminder in
                    panelReminderRow(reminder)
                },
                progressContent: {
                    AgentProgressView(progress: runtime.agentProgress)
                },
                activityContent: { trace in
                    PipelineTraceView(trace: trace, transcriptStore: transcriptStore, runUsage: runtime.pipelineRunUsage?.text(for: trace))
                        .padding(.horizontal, 8)
                }
            )

            Divider()

            dispatcherChoiceBar

            ComposerScope(composer) { composerArea }
        }
        .onAppear {
            sessionInspector.prefetch(
                conversations: chatHistory.conversations,
                projectRoot: conversation.projectRoot
            )
            restoreActiveConversationIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: .scopeAlertResolved)) { notification in
            if let reminderID = ScopeAlertReminderContext.resolvedReminderID(from: notification, for: conversation) {
                dismissedScopeAlertIDs.insert(reminderID)
            }
        }
        .onChange(of: chatHistory.conversations.count) {
            sessionInspector.prefetch(
                conversations: chatHistory.conversations,
                projectRoot: conversation.projectRoot
            )
            restoreActiveConversationIfNeeded()
        }
        .onChange(of: chatHistory.activeConversationId) {
            if !dispatcherMode {
                restoreActiveConversationIfNeeded(force: true)
            }
            conversation.refreshSessionGoalBanner()
        }
        .onChange(of: conversation.projectRoot) {
            hostedProviderNotice = PrivacyProfileStore.shared.noteConfiguredProviders(projectRoot: conversation.projectRoot)
            testbenchRunSettings.configure(projectRoot: conversation.projectRoot)
            agentFollowState.updateProjectRoot(conversation.projectRoot)
            restoreActiveConversationIfNeeded(force: true)
            conversation.refreshSessionGoalBanner()
        }
    }

    private var composerArea: some View {
        VStack(spacing: 0) {
            // @ mention autocomplete popup
            MentionPopupView(manager: mentionManager) { idx in
                mentionManager.selectResult(at: idx, inputText: &inputText)
            }

            attachedImagesStrip
            MentionChipsView(manager: mentionManager)
            mcpResourceChip
            ActiveSkillChipRow(runtime: runtime)

            // Composer: the draft on top, then one row of controls ordered by
            // how often a turn needs them. Attach sits leading; dictation and
            // the primary send/stop action sit trailing, all in one box size.
            VStack(alignment: .leading, spacing: 8) {
                TextField(
                    inputPlaceholder,
                    text: composer.textBinding,
                    axis: .vertical
                )
                    .font(AgentTypography.font(12, minimum: 11))
                    .textFieldStyle(.plain)
                    .lineLimit(1...6)
                    .focused($isInputFocused)
                    .accessibilityIdentifier("chat-composer-input")
                    .disabled(
                        dispatcherIsRouting
                            || pendingDispatcherChoice != nil
                            || conversation.pendingPlannerQuestion != nil
                            || !ComposerSendGate.canEditInput(
                                isProcessing: runtime.isProcessing,
                                canSteerActiveRun: conversation.canSteerActiveRun
                            )
                    )
                    .onChange(of: inputText) { mentionManager.checkForMention(in: inputText) }
                    .onChange(of: isInputFocused) { mentionManager.isInputFocused = isInputFocused }
                    .onAppear {
                        mentionManager.activate(
                            onSelectResult: { [self] in mentionManager.selectTopResult(inputText: &inputText) },
                            onSubmit: { [self] in sendMessage() },
                            onInsertNewline: { [self] in inputText += "\n" }
                        )
                    }
                    .onDisappear { mentionManager.deactivate() }
                    .background(ComposerEscapeMonitor(context: composerEscapeContext).allowsHitTesting(false))

                HStack(spacing: ComposerSendControls.spacing) {
                    composerAttachMenu

                    if isProcessingAttachment {
                        ProgressView()
                            .controlSize(.small)
                            .help(L10n.LLMPanelExt.processingAttachment)
                    }

                    Spacer(minLength: 0)

                    voiceDictationControl

                    composerSendActions
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            voiceDictationStatusRow

            tokenUsageFooter

            slashCommandHints
        }
    }

    private var modePicker: some View {
        // One outlined segmented control: how the assistant responds, as opposed
        // to the conversation tab strip above it.
        HStack(spacing: 0) {
            HStack(spacing: 2) {
                ForEach(ChatMode.visibleCases, id: \.self) { mode in
                    LLMPanelModeChipButton(
                        mode: mode,
                        isSelected: isSelectedMode(mode),
                        action: { switchMode(to: mode) }
                    )
                }
            }
            .padding(2)
            .overlay(
                RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                    .stroke(BurinColors.border, lineWidth: BurinControlTokens.hairlineWidth)
            )
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func isSelectedMode(_ mode: ChatMode) -> Bool {
        conversation.chatMode == mode || (mode == .ask && conversation.chatMode == .research)
    }

    private func includePanelTranscriptEntry(_ entry: ChatEntry) -> Bool {
        Self.panelShows(
            entry,
            isProcessing: runtime.isProcessing,
            hasPipelineTrace: runtime.pipelineTrace != nil,
            debugMode: debugModeEnabled
        )
    }

    /// Which entries the panel keeps. Once a run has a trace, only the
    /// conversation stream stays; the trace card stands in for the rest.
    static func panelShows(
        _ entry: ChatEntry,
        isProcessing: Bool,
        hasPipelineTrace: Bool,
        debugMode: Bool
    ) -> Bool {
        if entry.kind == .userMessage {
            return entry.origin == .ideUser
        }
        if hasPipelineTrace && entry.stream != .conversation && entry.kind != .assistantText {
            return false
        }
        if isProcessing || hasPipelineTrace {
            return entry.stream == .conversation
        }
        if debugMode {
            return true
        }
        return !entry.isInternalStep && entry.stream != .internalDebug
    }

    @ViewBuilder
    private func panelMessageView(_ entry: ChatEntry) -> some View {
        let canSteer = conversation.activeVMBridge?.promptDeliveryCapability.supportsSteer == true
        ChatEntryView(
            entry: entry,
            branchInfo: conversation.branchCount(for: entry.id),
            projectRoot: conversation.projectRoot,
            onRollback: { id in conversation.rollbackTo(entryId: id) },
            onRetry: { conversation.retryLastResponse() },
            onSwitchBranch: { idx in conversation.switchBranch(nodeId: entry.id, childIndex: idx) },
            onStartSideChat: showsSideChatWorkspace && entry.historyAnchor != nil ? { startSideChat(from: entry.id) } : nil,
            onReplacePendingInject: canSteer ? { id, replacement in
                conversation.replacePendingUserMessage(entryId: id, content: replacement)
            } : nil,
            onRevokePendingInject: canSteer ? { id in
                conversation.withdrawPendingUserMessage(entryId: id)
            } : nil,
            onPreviewTurnRewind: { id in Task { await conversation.prepareTurnRewind(entryId: id) } },
            pendingPlannerQuestionID: conversation.pendingPlannerQuestion?.id,
            plannerActionsAllowed: conversation.canChangeAssistantAccess,
            onSubmitPlannerAnswer: { id, answer in conversation.submitPlannerAnswer(entryID: id, answer: answer) },
            onSkipPlannerQuestion: { id in conversation.submitPlannerAnswer(entryID: id, answer: "whatever you think") },
            onApprovePlannerPlan: { id in conversation.approvePlannerPlan(entryID: id) },
            onAskPlannerPlanChanges: { id, changes in conversation.askForPlannerPlanChanges(entryID: id, changeRequest: changes) },
            onDiscardPlannerPlan: { id in conversation.discardPlannerPlan(entryID: id) }
        )
    }

}

extension LLMPanelView {
    typealias HitlPendingBanner = LLMPanelHitlPendingBanner
}

private extension View {
    func voiceDictationLifecycle(
        service: VoiceDictationService,
        onDraft: @escaping (String?) -> Void
    ) -> some View {
        onAppear { service.refreshAvailability() }
            .onChange(of: service.composedDraft) { _, draft in onDraft(draft) }
            .onDisappear { service.stop() }
    }
}
