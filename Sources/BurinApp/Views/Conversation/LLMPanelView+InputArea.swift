//
//  LLMPanelView+InputArea.swift
//  burin
//
//  Input area, plan mode bar, and slash command views for LLMPanelView.
//

import SwiftUI
import BurinCore
import AppKit

extension LLMPanelView {

    // MARK: - Panel Header

    /// One row: which chat this is, anything that needs attention, a new chat,
    /// and a menu for the rest.
    var panelHeader: some View {
        HStack(spacing: BurinSpacing.xs) {
            if showsConversationTabs, chatHistory.conversations.count > 1 {
                conversationTabStrip
            } else {
                panelTitle
                Spacer(minLength: 0)
            }

            headerStatus
                .fixedSize()

            if showsConversationTabs {
                newChatButton
            }
            moreMenu
        }
        .padding(.leading, BurinSpacing.md)
        .padding(.trailing, BurinSpacing.sm)
        .workbenchHeader()
        .borderBottom()
        .alert(L10n.LLMPanel.renameChat, isPresented: $isRenamingChat) {
            TextField("Name", text: $chatTitleDraft)
            Button("Rename") { renameActiveChat() }
            Button("Cancel", role: .cancel) { }
        }
    }

    var composerModelPicker: some View {
        CatalogModelPickerButton(
            modelRegistry: modelRegistry,
            accessibilityIdentifier: "chat-model-picker",
            isProviderConfigured: isProviderConfigured,
            wraps: true,
            onSelection: { model in
                if model.provider == .ollama { checkOllamaStatus() }
                if model.provider == .llamacpp { checkLlamacppStatus() }
            }
        )
        .help(L10n.LLMPanelExt.selectModel)
    }

    /// The chat's own name once it has one to show.
    private var panelTitle: some View {
        let chat = showsConversationTabs ? chatHistory.conversations.first : nil
        return Text(chat?.title ?? L10n.LLMPanelExt.aiAssistant)
            .font(.burin(BurinFontSize.headline, weight: .semibold))
            .lineLimit(1)
            .truncationMode(.tail)
            .help(chat.map { ChatTabView.help(for: $0, sessionMetadata: sessionInspector.metadata(for: $0)) } ?? "")
            .accessibilityAddTraits(.isHeader)
    }

    /// Shown only while there is something to act on.
    private var headerStatus: some View {
        HStack(spacing: BurinSpacing.xs) {
            if dispatcherMode {
                Button(action: { openDispatcherSessionDrawer?() }, label: {
                    HStack(spacing: 4) {
                        Image(systemName: "rectangle.stack")
                            .font(.burin(BurinFontSize.body))
                        Text("\(chatHistory.conversations.count)")
                            .font(.burin(BurinFontSize.label, weight: .medium))
                    }
                    .foregroundStyle(BurinColors.textMuted)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(BurinColors.surfaceSubtle)
                    .continuousCornerRadius(BurinCornerRadius.sm)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .help("Open dispatcher sessions")
                .accessibilityLabel("Open dispatcher sessions")
            }

            if dispatcherIsRouting {
                ProgressView()
                    .controlSize(.small)
                    .help("Routing message")
                    .accessibilityLabel("Routing message")
            }

            if !harnSidebarStore.hitlRequests.isEmpty {
                LLMPanelHitlPendingBanner(
                    count: harnSidebarStore.hitlRequests.count,
                    action: openHitlInbox
                )
            }

            if !harnSidebarStore.workflowNotifications.isEmpty {
                WorkflowInboxBanner(
                    count: harnSidebarStore.workflowNotifications.count,
                    requiresAttention: harnSidebarStore.workflowNotifications.contains {
                        $0.kind.requiresAttention
                    },
                    action: openWorkflowInbox
                )
            }

            if canShowDelegatedTaskExplorer {
                Button(action: { showDelegatedTaskExplorer = true }, label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.stack.3d.down.right")
                        Text("\(delegatedTaskExplorerCount)")
                            .font(.burin(BurinFontSize.label, weight: .medium))
                    }
                    .chromeIcon()
                })
                .buttonStyle(.plain)
                .help(L10n.TaskWorktrees.openExplorer(delegatedTaskExplorerCount))
                .accessibilityLabel(L10n.TaskWorktrees.openExplorer(delegatedTaskExplorerCount))
            }

        }
    }

    /// Everything the header does not need at a glance: how much the transcript
    /// shows, this chat's name, its panes and tracked file, session import and
    /// export, a Home task from this chat, and clearing the chat.
    private var moreMenu: some View {
        Menu {
            Section(L10n.TranscriptDensity.title) {
                TranscriptDensityMenuItems(store: TranscriptDensityStore.shared)
            }
            Divider()
            if conversation.chatMode == .agent {
                AgentFollowView(state: agentFollowState, isActionable: conversation.hasProjectOpen)
            }
            if showsSideChatWorkspace {
                Menu {
                    if paneWorkspace.visiblePanes.count == 1 {
                        Text("Single pane")
                    } else {
                        ForEach(paneWorkspace.visiblePanes) { pane in
                            Label(
                                pane.title,
                                systemImage: pane.conversation.isProcessing
                                    ? "circle.fill"
                                    : "arrow.triangle.branch"
                            )
                        }
                    }
                    Divider()
                    Picker("Layout", selection: Binding(
                        get: { paneWorkspace.layoutPreset },
                        set: { paneWorkspace.applyLayoutPreset($0, makePane: makeBlankPane(index:)) }
                    )) {
                        ForEach(AgentPaneLayoutPreset.allCases) { preset in
                            Label(preset.displayName, systemImage: preset.systemImage)
                                .tag(preset)
                        }
                    }
                    Picker("Isolation", selection: Binding(
                        get: { paneWorkspace.isolationTier },
                        set: { setPaneIsolationTier($0) }
                    )) {
                        ForEach(AgentPaneIsolationTier.allCases) { tier in
                            Label(tier.displayName, systemImage: tier.systemImage)
                                .tag(tier)
                        }
                    }
                } label: {
                    Label("Session tree", systemImage: "point.3.connected.trianglepath.dotted")
                }
                .help("Switch between related chats and arrange their panes, layout, and workspace isolation")
            }
            if showsConversationTabs, let activeID = chatHistory.activeConversationId {
                Divider()
                Button(L10n.LLMPanel.renameChatMenu) {
                    chatTitleDraft = chatHistory.conversation(id: activeID)?.title ?? ""
                    isRenamingChat = true
                }
                Button(L10n.Accessibility.closeChat) { closeChat(activeID) }
            }
            Divider()
            if !conversation.entries.isEmpty, onCreateTaskFromChat != nil {
                Button(action: { createTaskFromActiveChat() }, label: {
                    Label("Create Home task from chat", systemImage: "checklist")
                })
            }
            if canShowSessionPortabilityMenu {
                if !conversation.entries.isEmpty, onCreateTaskFromChat != nil { Divider() }
                Button(action: { importSessionBundle() }, label: {
                    Label("Import session bundle...", systemImage: "tray.and.arrow.down")
                })

                if activeRunRecordPathForSessionPortability != nil {
                    Divider()
                    Button(action: { exportConversation() }, label: {
                        Label("Export sanitized bundle...", systemImage: "square.and.arrow.up")
                    })
                } else if !conversation.entries.isEmpty {
                    Divider()
                    Button(action: { exportConversation() }, label: {
                        Label("Export Markdown transcript...", systemImage: "doc.text")
                    })
                }
                // Redaction preview and local bundles are for people debugging Burin.
                if debugModeEnabled, activeRunRecordPathForSessionPortability != nil {
                    Divider()
                    Button(action: { previewSessionBundleRedactions() }, label: {
                        Label("Preview bundle redactions", systemImage: "eye")
                    })
                    Button(action: { exportLocalSessionBundle() }, label: {
                        Label("Export local bundle...", systemImage: "externaldrive")
                    })
                }
            }
            if !conversation.entries.isEmpty {
                Divider()
                Button(role: .destructive, action: { isConfirmingClearConversation = true }, label: {
                    Label(L10n.LLMPanelExt.clearConversation, systemImage: "trash")
                })
            }
        } label: {
            Image(systemName: "ellipsis")
                .chromeIcon()
        }
        .chromeIconMenu()
        .help("More chat actions")
        .accessibilityLabel("More chat actions")
        .confirmationDialog(
            L10n.LLMPanelExt.clearConversation,
            isPresented: $isConfirmingClearConversation,
            titleVisibility: .visible
        ) {
            Button(L10n.LLMPanelExt.clearConversation, role: .destructive) {
                conversation.clearConversation()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This clears all messages in the current conversation. This can't be undone.")
        }
    }

    // MARK: - Attached Images

    @ViewBuilder
    var attachedImagesStrip: some View {
        if !attachedImages.isEmpty {
            ImageAttachmentStrip(images: $attachedImages, horizontalPadding: 10)
        }
    }

    // MARK: - MCP Resource Chip

    @ViewBuilder
    var mcpResourceChip: some View {
        if attachments.pendingResourceContent != nil {
            HStack(spacing: 4) {
                HStack(spacing: 3) {
                    Image(systemName: "books.vertical").font(.burin(BurinFontSize.micro)).foregroundColor(BurinColors.info)
                    Text(L10n.LLMPanelExt.mcpResourceAttached).font(.burin(BurinFontSize.caption))
                    BurinIconButton(title: L10n.Accessibility.removeAttachedResource, systemImage: "xmark",
                                    help: L10n.LLMPanelExt.removeAttachedResourceHint) {
                        attachments.pendingResourceContent = nil
                    }
                }
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(BurinColors.diffChanged).continuousCornerRadius(BurinCornerRadius.sm)
                Spacer()
            }
            .padding(.horizontal, 10)
        }
    }

    // MARK: - Voice Dictation

    @ViewBuilder
    var voiceDictationControl: some View {
        if voiceDictation.isVisible {
            switch voiceDictation.availability {
            case .preparingAssets:
                ProgressView()
                    .controlSize(.small)
                    .help(voiceDictation.buttonHelp)
                    .accessibilityLabel("Preparing dictation")
            case .available:
                Button(action: toggleVoiceDictation) {
                    Image(systemName: voiceDictation.state.isListening ? "mic.circle.fill" : "mic")
                        .font(.burin(ComposerSendControls.glyphSize))
                        .foregroundColor(voiceDictation.state.isListening ? .red : .secondary)
                        .frame(width: ComposerSendControls.controlSide, height: ComposerSendControls.controlSide)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .plainButtonHover()
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(!canToggleVoiceDictation)
                .help(voiceDictation.buttonHelp)
                .accessibilityLabel(
                    voiceDictation.state.isActive
                        ? "Stop on-device dictation"
                        : "Start on-device dictation"
                )
                .accessibilityHint("Audio is transcribed on this Mac into the composer draft.")
            case .checking, .unavailable:
                EmptyView()
            }
        }
    }

    func voiceDictationStatusChip(_ status: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: voiceDictation.state.isListening ? "waveform" : "mic")
                .font(.burin(BurinFontSize.micro))
            Text(status)
                .font(.burin(BurinFontSize.caption))
                .lineLimit(1)
        }
        .foregroundColor(voiceDictationStatusColor)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(voiceDictationStatusColor.opacity(0.1))
        .continuousCornerRadius(BurinCornerRadius.sm)
        .accessibilityLabel(status)
    }

    var canToggleVoiceDictation: Bool {
        if voiceDictation.state.isActive { return true }
        return !runtime.isProcessing
            && !dispatcherIsRouting
            && pendingDispatcherChoice == nil
            && conversation.pendingPlannerQuestion == nil
            && voiceDictation.canStart
    }

    var voiceDictationStatusColor: Color {
        switch voiceDictation.state {
        case .failed:
            return .orange
        case .listening:
            return .red
        case .preparing, .stopping:
            return BurinColors.accent
        case .idle:
            return .secondary
        }
    }

    func toggleVoiceDictation() {
        if !voiceDictation.state.isActive {
            isInputFocused = true
        }
        voiceDictation.toggle(existingDraft: inputText)
    }

    func applyVoiceDictationDraft(_ draft: String?) {
        guard let draft else { return }
        inputText = draft
        mentionManager.checkForMention(in: inputText)
        isInputFocused = true
    }

    @ViewBuilder
    var voiceDictationStatusRow: some View {
        if let status = voiceDictation.state.statusText {
            HStack {
                voiceDictationStatusChip(status)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 2)
        }
    }

    // MARK: - Reminders

    /// A scope alert gets the same add-root / re-anchor bar as the full-window
    /// view. The editor shell owns the confirmation sheets and the workspace of
    /// the main panel's conversation, so only that panel offers the actions;
    /// side-chat and dispatcher panes show the alert as a notice. The bar hides
    /// once the shell reports the request settled (`.scopeAlertResolved`).
    @ViewBuilder
    func panelReminderRow(_ reminder: ReminderEntry) -> some View {
        if dismissedScopeAlertIDs.contains(reminder.id) {
            EmptyView()
        } else if ownsShellWorkspace,
                  let scopeAlert = ScopeAlertReminderContext(reminder: reminder, workspace: conversation.workspace) {
            ScopeAlertActionBar(
                context: scopeAlert,
                onAddRoot: { scopeAlert.post(.addRootToWorkspace, from: conversation) },
                onReanchor: { scopeAlert.post(.reanchorWorkspace, from: conversation) },
                onIgnore: { dismissedScopeAlertIDs.insert(reminder.id) }
            )
        } else {
            ReminderChipView(reminder: reminder)
        }
    }

    /// The editor's main assistant panel, whose conversation the shell mounts
    /// roots for. Side-chat panes and the dispatcher hold other conversations.
    var ownsShellWorkspace: Bool {
        paneID == nil && !dispatcherMode
    }

    // MARK: - Attach Menu

    /// Secondary inputs live behind one control so the composer row carries
    /// only what a person reaches for on most turns.
    var composerAttachMenu: some View {
        Menu {
            Button(action: pasteImageFromClipboard) {
                Label(L10n.LLMPanelExt.pasteImage, systemImage: "photo.badge.plus")
            }
            Button(action: insertMentionTrigger) {
                Label(L10n.LLMPanelExt.mentionFile, systemImage: "at")
            }
        } label: {
            Image(systemName: "plus.circle")
                .chromeIcon(font: .burin(ComposerSendControls.glyphSize), side: ComposerSendControls.controlSide)
        }
        .chromeIconMenu()
        .help(L10n.LLMPanelExt.attach)
        .accessibilityLabel(L10n.LLMPanelExt.attach)
        .accessibilityIdentifier("chat-composer-attach")
    }

    func insertMentionTrigger() {
        if !inputText.isEmpty && !inputText.hasSuffix(" ") && !inputText.hasSuffix("\n") {
            inputText += " "
        }
        inputText += "@"
        isInputFocused = true
        mentionManager.checkForMention(in: inputText)
    }

    @ViewBuilder
    var dispatcherChoiceBar: some View {
        if let pending = pendingDispatcherChoice {
            HStack(spacing: 8) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(BurinColors.accent)

                Text(dispatcherQuestion(for: pending.decision))
                    .font(AgentTypography.font(11, minimum: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(2)

                Spacer()

                Button("Continue") {
                    resolveDispatcherChoice(pending, as: .continue)
                }
                .buttonStyle(.burinStandard)
                .controlSize(.small)

                Button("Start fresh") {
                    resolveDispatcherChoice(pending, as: .new)
                }
                .buttonStyle(.burinStandard)
                .controlSize(.small)

                Button(action: { pendingDispatcherChoice = nil }, label: {
                    Image(systemName: "xmark")
                        .frame(width: 18, height: 18)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .help("Dismiss")
                .accessibilityLabel("Dismiss dispatcher choice")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(BurinColors.accentWash)
        }
    }

    // MARK: - Token Usage Footer

    /// What the footer under the composer shows. By default only context
    /// fullness, and only once it is worth acting on; token totals, call
    /// counts, and cost appear when Settings > Usage & costs > "Show usage under
    /// the composer" is on.
    var composerUsage: ComposerUsageFooter {
        let window = selectedModelEffectiveContextWindow
        let current = resolvedCurrentContextTokens
        return ComposerUsageFooter(
            showsDetails: costTracker.showUsageInComposer,
            contextFraction: resolvedContextUsagePercent,
            contextTokens: current > 0 && window > 0 ? current : nil,
            contextWindow: window,
            totalTokens: resolvedTokenCount,
            usageDetail: resolvedUsageDetailText,
            cost: composerCostText
        )
    }

    private var composerCostText: String? {
        guard costTracker.showCostInChat, let displayedCost = resolvedDisplayedCost else { return nil }
        if isLocalModel { return L10n.LLMPanelExt.localModelCost }
        if displayedCost == 0 { return "$0.00" }
        return HarnSessionMetadata.formatCost(displayedCost, partial: resolvedCostIsPartial)
    }

    @ViewBuilder
    var tokenUsageFooter: some View {
        let usage = composerUsage
        let details = usage.detailText
        let fullness = usage.fullnessText
        if details != nil || fullness != nil {
            HStack(spacing: 6) {
                if let details {
                    Text(details)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundColor(.secondary.opacity(0.8))
                        .accessibilityIdentifier("chat-usage-details")
                }
                Spacer(minLength: 4)
                if let fullness {
                    Text(fullness)
                        .lineLimit(1)
                        .fixedSize()
                        .foregroundColor(contextUsageColor)
                        .help(usage.fullnessHelp ?? fullness)
                        .accessibilityIdentifier("chat-context-fullness")
                }
            }
            .font(.burin(BurinFontSize.caption))
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
        }
    }

    // MARK: - Slash Command Hints

    @ViewBuilder
    var slashCommandHints: some View {
        if inputText.hasPrefix("/") {
            let rows = slashCommandHintRows

            VStack(alignment: .leading, spacing: 2) {
                if !rows.isEmpty {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(rows) { row in
                            HStack(spacing: 6) {
                                Text(row.name)
                                    .font(AgentTypography.font(10, weight: .medium, minimum: 10))
                                    .foregroundColor(BurinColors.accent)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                Text(row.description)
                                    .font(.burin(BurinFontSize.caption))
                                    .foregroundColor(.gray.opacity(0.5))
                                    .lineLimit(1)
                                Spacer()
                            }
                            .padding(.vertical, 2).padding(.horizontal, 4)
                            .contentShape(Rectangle())
                            .onTapGesture { inputText = row.name + " " }
                        }
                    }
                }
            }
            .padding(.horizontal, 10).padding(.bottom, 2)
        }
    }

    private var slashCommandHintRows: [SlashCommandHintRow] {
        let query = String(inputText.dropFirst())
        let builtInRows = SlashCommandRegistry.shared
            .suggestedCommands(matching: query, limit: SlashCommandHintRow.maxCount)
            .map { command in
                SlashCommandHintRow(name: command.name, description: command.description)
            }
        var seen = Set(builtInRows.map(\.name))
        let remaining = max(SlashCommandHintRow.maxCount - builtInRows.count, 0)
        guard remaining > 0 else { return builtInRows }

        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let customRows = CustomCommandService.shared.commands.compactMap { command -> SlashCommandHintRow? in
            let name = "/\(command.name)"
            guard seen.insert(name).inserted else { return nil }
            if !normalizedQuery.isEmpty {
                let searchable = "\(name) \(command.description)".lowercased()
                guard searchable.contains(normalizedQuery) else { return nil }
            }
            return SlashCommandHintRow(name: name, description: command.description)
        }

        return builtInRows + Array(customRows.prefix(remaining))
    }

}

private struct SlashCommandHintRow: Identifiable {
    static let maxCount = 16

    let name: String
    let description: String

    var id: String { name }
}
