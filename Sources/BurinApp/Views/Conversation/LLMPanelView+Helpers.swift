//
//  LLMPanelView+Helpers.swift
//  burin
//

import SwiftUI
import BurinCore
import os

private let llmPanelHelpersLogger = Logger(subsystem: "com.burin.code", category: "LLMPanelHelpers")

extension LLMPanelView {
    // MARK: - Chat Tab Helpers

    var codemodTranscriptApplyHandler: ((ToolCallEntry, RuleCodemodResult) -> Void)? {
        guard !runtime.isProcessing else { return nil }
        return { entry, result in
            conversation.requestCodemodApplyFromTranscript(entry: entry, result: result)
        }
    }

    /// Every tab whole when they fit. Otherwise a page of tabs scrolls
    /// horizontally behind a pinned menu that lists every conversation, so a
    /// tab cut off at the panel edge is never the only way to reach it.
    @ViewBuilder
    var conversationTabStrip: some View {
        if chatHistory.conversations.count > ChatTabPage.size {
            scrollingConversationTabs
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    conversationTabs
                    Spacer(minLength: 0)
                }
                scrollingConversationTabs
            }
        }
    }

    private var scrollingConversationTabs: some View {
        HStack(spacing: 4) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) { conversationTabs }
                }
                .horizontalStripScroll()
                // Fade the trailing edge so a tab cut by the panel reads as
                // more to scroll, not as a clipped label.
                .mask {
                    HStack(spacing: 0) {
                        Rectangle()
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: 24)
                    }
                }
                .onAppear {
                    if let id = chatHistory.activeConversationId { proxy.scrollTo(id) }
                }
                .onChange(of: chatHistory.activeConversationId) { _, id in
                    guard let id else { return }
                    withAnimation(BurinMotion.standard) { proxy.scrollTo(id) }
                }
            }
            conversationMenu
        }
    }

    private var conversationTabs: some View {
        let chats = chatHistory.conversations
        let active = chats.firstIndex { $0.id == chatHistory.activeConversationId }
        return ForEach(chats[ChatTabPage.range(count: chats.count, active: active)]) { conv in
            chatTab(conv, sessionMetadata: sessionInspector.metadata(for: conv))
                .id(conv.id)
        }
    }

    private var conversationMenu: some View {
        Menu {
            ForEach(chatHistory.conversations) { conv in
                Button {
                    switchToChat(conv.id)
                } label: {
                    if chatHistory.activeConversationId == conv.id {
                        Label(conv.title, systemImage: "checkmark")
                    } else {
                        Text(conv.title)
                    }
                }
            }
        } label: {
            HStack(spacing: 2) {
                Text("\(chatHistory.conversations.count)")
                    .monospacedDigit()
                Image(systemName: "chevron.down")
                    .font(.burin(BurinFontSize.caption, weight: .medium))
            }
            .font(.burin(BurinFontSize.body, weight: .medium))
            .foregroundStyle(BurinColors.textMuted)
            .padding(.horizontal, BurinSpacing.xs)
            .frame(height: BurinTabChrome.height)
            .contentShape(Rectangle())
        }
        .chromeIconMenu()
        .help(L10n.LLMPanel.switchConversation)
        .accessibilityLabel(L10n.LLMPanel.switchConversation)
    }

    var newChatButton: some View {
        Button(action: newChat) {
            Image(systemName: "plus")
                .chromeIcon()
        }
        .buttonStyle(.plain)
        .plainButtonHover()
        .help(L10n.LLMPanel.newChat)
        .accessibilityLabel(L10n.LLMPanel.newChat)
    }

    func renameActiveChat() {
        let title = chatTitleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let id = chatHistory.activeConversationId else { return }
        chatHistory.renameConversation(id: id, title: title)
    }

    func chatTab(_ conv: SavedConversation, sessionMetadata: HarnSessionMetadata?) -> some View {
        ChatTabView(
            conv: conv,
            sessionMetadata: sessionMetadata,
            isActive: chatHistory.activeConversationId == conv.id,
            onSelect: { switchToChat(conv.id) },
            onClose: { if conv.canonicalSessionID == nil { closeChat(conv.id) } else { chatToDelete = conv } },
            onRename: { chatHistory.renameConversation(id: conv.id, title: $0) }
        )
    }

    func closeChat(_ id: UUID) { chatHistory.deleteConversation(id: id) }

    /// A deleted chat takes its draft with it, but only while it is the open one.
    func followDeletion(_ deletion: ChatHistoryService.Deletion) {
        guard conversation.usesChatHistorySessionGoal, deletion.stage == .finished(wasOpen: true) else { return }
        inputText = ""
        attachedImages = []
        isProcessingAttachment = false
    }

    func switchMode(to mode: ChatMode) {
        guard mode != conversation.chatMode else { return }
        if !conversation.entries.isEmpty {
            newChat()
        }
        conversation.chatMode = mode
    }

    func newChat() {
        if conversation.usesChatHistorySessionGoal {
            saveCurrentConversationImmediately()
            chatHistory.createConversation()
        }
        conversation.clearConversation()
        conversation.currentRunRecordPath = nil
        conversation.taskState.clear()
    }

    func createTaskFromActiveChat() {
        guard let onCreateTaskFromChat,
              let request = activeChatTaskRequest() else {
            return
        }
        saveCurrentConversationImmediately()
        onCreateTaskFromChat(request)
    }

    func startSideChat(from entryId: UUID) {
        guard let eventIndex = conversation.tree.activePathIndex(of: entryId) else { return }
        let prefixNodes = Array(conversation.tree.activePath().prefix(eventIndex + 1))
        guard let anchor = prefixNodes.last?.entry.historyAnchor else { return }
        let paneNumber = paneWorkspace.panes.count + 1
        let sideConversation = makePaneConversation()
        sideConversation.entries = prefixNodes.map(\.entry)
        sideConversation.rebuildMessageHistory()

        sideConversation.pendingSideChatFork = HarnSessionForkRequest(anchor: anchor, branchName: "Agent \(paneNumber)")
        sideConversation.pendingSideChatParentRegistryId = conversation.currentHarnRegistrySessionId?.uuidString
        sideConversation.pendingSideChatForkEventIndex = eventIndex + 1

        let pane = AgentPaneSession(
            title: "Agent \(paneNumber) - event \(eventIndex + 1)",
            isPrimary: false,
            forkEventIndex: eventIndex + 1,
            conversation: sideConversation
        )
        paneWorkspace.appendPane(pane)
    }

    func makeBlankPane(index: Int) -> AgentPaneSession {
        AgentPaneSession(
            title: "Agent \(index)",
            conversation: makePaneConversation()
        )
    }

    private func makePaneConversation() -> ConversationManager {
        let paneConversation = ConversationManager(defaults: conversation.userDefaults)
        paneConversation.windowServices = conversation.windowServices
        paneConversation.configure(apiKey: "", projectRoot: conversation.projectRoot)
        paneConversation.activeFilePath = conversation.activeFilePath
        paneConversation.worktreeInfo = paneWorkspace.isolationTier.usesIndependentWorkspace
            ? nil
            : conversation.worktreeInfo
        paneConversation.worktreePerPane = paneWorkspace.isolationTier.usesIndependentWorkspace
        paneConversation.userRules = conversation.userRules
        paneConversation.chatMode = conversation.chatMode
        paneConversation.usesChatHistorySessionGoal = false
        paneConversation.loadedSkillNames = conversation.loadedSkillNames
        paneConversation.loadedSkillPrompts = conversation.loadedSkillPrompts
        return paneConversation
    }

    private func activeChatTaskRequest() -> DashboardChatTaskRequest? {
        let savedChatID = conversation.savedChatID
        let savedConversation = savedChatID.flatMap { chatHistory.conversation(id: $0) }
        let title = taskTitle(savedConversation: savedConversation)
        guard !title.isEmpty else { return nil }

        let runRecordID = runtime.pipelineTrace?.runRecord?.absolutePath?.lastPathComponentForTaskRequest
            ?? runtime.pipelineTrace?.runRecord?.path.lastPathComponentForTaskRequest
            ?? conversation.currentRunRecordPath?.lastPathComponentForTaskRequest
        let runIDs = [
            conversation.currentHarnRegistrySessionId?.uuidString,
            runRecordID
        ].compactMap { $0 }.deduplicatedTaskRequestValues

        return DashboardChatTaskRequest(
            title: title,
            summary: taskSummary(),
            conversationID: savedChatID?.uuidString,
            workflowID: runtime.pipelineTrace?.runRecord?.workflow.trimmedNonEmpty,
            runIDs: runIDs
        )
    }

    private func taskTitle(savedConversation: SavedConversation?) -> String {
        if let title = savedConversation?.title.trimmedNonEmpty,
           title.lowercased() != "new chat" {
            return title.truncatedTaskRequestText(limit: 80)
        }
        if let userText = conversation.entries.last(where: { $0.kind == .userMessage })?.text {
            return userText.firstLineForTaskRequest.truncatedTaskRequestText(limit: 80)
        }
        return savedConversation?.messages.last?.text.firstLineForTaskRequest.truncatedTaskRequestText(limit: 80) ?? ""
    }

    private func taskSummary() -> String? {
        let visibleLines = conversation.entries
            .filter { $0.kind == .userMessage || $0.kind == .assistantText || $0.kind == .plannerPlan }
            .suffix(4)
            .map { entry in
                let speaker = entry.kind == .userMessage ? "User" : "Assistant"
                return "\(speaker): \(entry.text.firstLineForTaskRequest)"
            }
        let summary = visibleLines.joined(separator: "\n")
        return summary.trimmedNonEmpty?.truncatedTaskRequestText(limit: 500)
    }

    func switchToChat(_ id: UUID) {
        // A chat of another project has no messages here and no session to go on.
        guard id != chatHistory.activeConversationId, chatHistory.conversation(id: id) != nil else { return }

        // Save current with full context
        saveCurrentConversationImmediately()

        // Restore selected
        chatHistory.activeConversationId = id
        conversation.clearConversation()
        conversation.currentRunRecordPath = chatHistory.restoreRunRecordPath(for: id)
        conversation.taskState.restore(
            trace: runtime.pipelineTrace,
            runRecordPath: conversation.currentRunRecordPath,
            projectRoot: conversation.projectRoot
        )

        restoreConversation(id)
    }

    /// Save current conversation with debounce (called after agent turns)
    func saveCurrentConversation() {
        guard let id = conversation.savedChatID else { return }
        let lastRunRecordPath = runtime.pipelineTrace?.runRecord?.absolutePath
            ?? conversation.currentRunRecordPath
        conversation.currentRunRecordPath = lastRunRecordPath
        let children = SubagentCheckpointBuilder.checkpointChildren(
            trace: runtime.pipelineTrace,
            transcriptStore: transcriptStore,
            existing: chatHistory.conversation(id: id)?.children
        )
        chatHistory.saveEntries(
            conversation.entries,
            for: id,
            tokenCount: runtime.estimatedTokensUsed,
            lastRunRecordPath: lastRunRecordPath,
            children: children
        )
        if let lastRunRecordPath {
            sessionInspector.inspect(path: lastRunRecordPath, projectRoot: conversation.projectRoot)
        }
    }

    /// Save current conversation immediately without debounce (for app quit, conversation switch)
    func saveCurrentConversationImmediately() {
        guard let id = conversation.savedChatID else { return }
        let lastRunRecordPath = runtime.pipelineTrace?.runRecord?.absolutePath
            ?? conversation.currentRunRecordPath
        conversation.currentRunRecordPath = lastRunRecordPath
        let children = SubagentCheckpointBuilder.checkpointChildren(
            trace: runtime.pipelineTrace,
            transcriptStore: transcriptStore,
            existing: chatHistory.conversation(id: id)?.children
        )
        chatHistory.saveEntriesImmediately(
            conversation.entries,
            for: id,
            tokenCount: runtime.estimatedTokensUsed,
            lastRunRecordPath: lastRunRecordPath,
            children: children
        )
        if let lastRunRecordPath {
            sessionInspector.inspect(path: lastRunRecordPath, projectRoot: conversation.projectRoot)
        }
    }

    /// Show the selected chat. `force` means the selection itself moved; other
    /// callers may only fill an empty pane.
    func restoreActiveConversationIfNeeded(force: Bool = false) {
        // Side chats keep their own transcript whatever chat is selected.
        guard conversation.usesChatHistorySessionGoal,
              chatHistory.isFor(conversation.projectRoot),
              !conversation.admittingTurn, !runtime.isProcessing else { return }
        let hasTranscript = !conversation.entries.isEmpty
        if !force && hasTranscript { return }
        guard let activeId = chatHistory.activeConversationId else {
            // The last chat was deleted, or nothing is loaded yet.
            conversation.clearConversation()
            return
        }
        if hasTranscript && conversation.savedConversationID == activeId { return }
        conversation.currentRunRecordPath = chatHistory.restoreRunRecordPath(for: activeId)
        conversation.taskState.restore(
            trace: runtime.pipelineTrace,
            runRecordPath: conversation.currentRunRecordPath,
            projectRoot: conversation.projectRoot
        )
        restoreConversation(activeId)
    }

    /// A selection that moved during a turn was held back. Apply it once the
    /// turn ends, after its reply is saved to its own chat.
    func applySelectionHeldDuringTurn() {
        guard !dispatcherMode, let shown = conversation.savedConversationID,
              let selected = chatHistory.activeConversationId, shown != selected else { return }
        saveCurrentConversationImmediately()
        restoreActiveConversationIfNeeded(force: true)
    }

    private func restoreConversation(_ id: UUID) {
        let saved = chatHistory.conversation(id: id)
        let sessionID = saved?.history.source == .harnProjection ? saved?.history.harnSessionId : nil
        conversation.prepareTranscriptRestore(sessionID: sessionID, conversationID: id)
        let savedEntries = chatHistory.restoreEntries(for: id)
        guard chatHistory.conversation(id: id)?.history.source != .harnProjection,
              let runRecordPath = chatHistory.restoreRunRecordPath(for: id), !runRecordPath.isEmpty else {
            conversation.entries = savedEntries
            conversation.restoreCanonicalTranscript(savedEntries, sessionID: sessionID)
            conversation.rebuildMessageHistory()
            conversation.updateContextUsage()
            conversation.taskState.clear()
            conversation.restoreCheckpointedSubagents(chatHistory.conversation(id: id)?.children)
            return
        }

        let projectRoot = conversation.projectRoot
        let generation = conversation.executionGeneration
        Task {
            let restoredEntries = await sessionInspector.restoreEntries(
                path: runRecordPath,
                projectRoot: projectRoot
            ) ?? []
            let history = await sessionInspector.restoreMessageHistory(
                path: runRecordPath,
                projectRoot: projectRoot
            ) ?? []
            let metadata = await sessionInspector.inspectMetadata(
                path: runRecordPath,
                projectRoot: projectRoot
            )
            await MainActor.run {
                guard conversation.projectRoot == projectRoot,
                      conversation.executionGeneration == generation,
                      chatHistory.activeConversationId == id,
                      !conversation.admittingTurn,
                      !runtime.isProcessing else { return }
                conversation.entries = savedEntries.isEmpty ? restoredEntries : savedEntries
                conversation.restoreCanonicalTranscript(conversation.entries, sessionID: nil)
                conversation.restoreMessageHistory(history)
                conversation.updateContextUsage()
                conversation.taskState.restore(
                    trace: runtime.pipelineTrace,
                    runRecordPath: runRecordPath,
                    projectRoot: projectRoot
                )
                if let sessionTokens = metadata?.usage?.totalTokens, sessionTokens > 0 {
                    runtime.estimatedTokensUsed = max(runtime.estimatedTokensUsed, sessionTokens)
                    let window = conversation.currentModelContextWindow
                    runtime.contextUsagePercent = window > 0
                        ? Double(runtime.estimatedTokensUsed) / Double(window)
                        : 0.0
                }
                conversation.restoreCheckpointedSubagents(chatHistory.conversation(id: id)?.children)
            }
        }
    }

    var activeSessionMetadata: HarnSessionMetadata? {
        if let runRecordPath = conversation.currentRunRecordPath, !runRecordPath.isEmpty {
            return sessionInspector.metadataByPath[runRecordPath]
        }
        guard let activeId = conversation.savedChatID,
              let conversation = chatHistory.conversations.first(where: { $0.id == activeId }),
              let runRecordPath = conversation.lastRunRecordPath
        else {
            return nil
        }
        return sessionInspector.metadataByPath[runRecordPath]
    }

    var activeRunRecordPathForDelegatedTasks: String? {
        if let runRecordPath = conversation.currentRunRecordPath, !runRecordPath.isEmpty {
            return runRecordPath
        }
        guard let activeId = conversation.savedChatID else { return nil }
        return chatHistory.restoreRunRecordPath(for: activeId)
    }

    var delegatedTaskExplorerCount: Int {
        let liveWorkerIds = Set(runtime.pipelineTrace?.workerUpdates.map(\.workerId) ?? [])
        let persistedCount = activeSessionMetadata?.delegatedTaskCount ?? 0
        return max(liveWorkerIds.count, persistedCount)
    }

    var canShowDelegatedTaskExplorer: Bool {
        delegatedTaskExplorerCount > 0 && !conversation.projectRoot.isEmpty
    }

    /// Cumulative tokens spent across all LLM calls in the current trace (for informational display)
    var liveTraceTokenCount: Int {
        guard let trace = runtime.pipelineTrace else { return 0 }
        return trace.steps
            .flatMap(\.events)
            .reduce(0) { partial, event in
                partial + (event.inputTokens ?? 0) + (event.outputTokens ?? 0)
            }
    }

    /// Input tokens of the most recent LLM call — the actual current context window size.
    /// This is what was sent to the model on the last call, not the cumulative spend.
    var liveContextWindowTokens: Int {
        guard let trace = runtime.pipelineTrace else { return 0 }
        let llmEvents = trace.steps.flatMap(\.events).filter { $0.inputTokens != nil }
        return llmEvents.last?.inputTokens ?? 0
    }

    /// Total cumulative tokens spent (for display as "X tokens used across N calls")
    var resolvedTokenCount: Int {
        max(
            liveTraceTokenCount,
            activeSessionMetadata?.usage?.totalTokens ?? 0
        )
    }

    /// Best available estimate of the actual prompt window used by the latest model call.
    var resolvedCurrentContextTokens: Int {
        if liveContextWindowTokens > 0 {
            return liveContextWindowTokens
        }
        return runtime.estimatedTokensUsed
    }

    /// Context window fill % based on the last LLM call's actual input token count.
    /// More accurate than Swift's estimated cumulative sum.
    var resolvedContextUsagePercent: Double {
        let window = selectedModelEffectiveContextWindow
        guard window > 0 else { return 0 }
        let contextTokens = liveContextWindowTokens > 0
            ? liveContextWindowTokens
            : runtime.estimatedTokensUsed
        return Double(contextTokens) / Double(window)
    }

    /// True when the displayed cost covers only the calls Harn could price.
    var resolvedCostIsPartial: Bool {
        guard (activeSessionMetadata?.usage?.totalCost ?? 0) > 0 else { return false }
        return activeSessionMetadata?.usage?.isCostPartial ?? false
    }

    var resolvedDisplayedCost: Double? {
        let persistedCost = activeSessionMetadata?.usage?.totalCost ?? 0
        if persistedCost > 0 {
            return persistedCost
        }
        let liveCost = costTracker.sessionCostUSD
        if liveCost > 0 { return liveCost }
        return isLocalModel ? 0 : nil
    }

    /// The catalog identifies local runtimes independently of pricing coverage.
    var isLocalModel: Bool {
        ProviderRegistry.shared.provider(named: modelRegistry.selectedProvider.harnName)?
            .classification.lowercased() == "local"
    }

    var resolvedUsageDetailText: String? {
        if let usageText = activeSessionMetadata?.usageDetailText {
            return usageText
        }
        guard runtime.isProcessing, let trace = runtime.pipelineTrace else { return nil }
        let llmCalls = trace.steps.flatMap(\.events).filter { $0.kind == .llm }.count
        return llmCalls > 0 ? "\(llmCalls) call\(llmCalls == 1 ? "" : "s")" : nil
    }

}
