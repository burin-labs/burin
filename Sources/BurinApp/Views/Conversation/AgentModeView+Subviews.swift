//
//  AgentModeView+Subviews.swift
//  burin
//

import BurinCore
import SwiftUI
import os

private let agentModeSubviewsLogger = Logger(subsystem: "com.burin.code", category: "AgentModeSubviews")

// MARK: - Agent Mode View

struct AgentModeView: View {
    @ObservedObject var conversation: ConversationManager
    @ObservedObject var runtime: ConversationRuntimeState
    @ObservedObject var fileSystem: FileSystemModel
    @ObservedObject var harnSidebarStore: HarnOrchestratorSidebarStore
    /// Observed so tool call group rendering re-renders on every mutation.
    @ObservedObject var transcriptStore: TranscriptStore
    @AppStorage(ConversationManager.debugModeDefaultsKey) var debugModeEnabled = false
    @StateObject var artifactManager = ArtifactManager.shared
    @StateObject var modelRegistry = ModelRegistry.shared
    @StateObject var sessionReadiness = BurinSessionReadiness.shared
    @StateObject var secrets = SecretsManager.shared
    @StateObject var costTracker = CostTracker.shared
    @StateObject var composer = ComposerState()
    @State var attachedImages: [Data] = []
    @State var isProcessingAttachment = false
    @AppStorage("burin_showPersonas") var showPersonas = false
    @State var isAuditTrailPresented = false
    @State var isConfirmingClearConversation = false
    @State var pendingAddRootRequest: WorkspaceRootMountRequest?
    @State var pendingReanchorRequest: WorkspaceReanchorRequest?
    @State var dismissedScopeAlertIDs: Set<String> = []
    @State var isQuickSteerPresented = false
    @State var isTurnRewindPickerPresented = false
    @StateObject var auditTrailController = AuditTrailController()
    @FocusState private var isInputFocused: Bool
    let openWorkflowInbox: () -> Void

    init(
        conversation: ConversationManager,
        fileSystem: FileSystemModel,
        harnSidebarStore: HarnOrchestratorSidebarStore,
        openWorkflowInbox: @escaping () -> Void = {}
    ) {
        self.conversation = conversation
        self.runtime = conversation.runtimeState
        self.fileSystem = fileSystem
        self.harnSidebarStore = harnSidebarStore
        self.transcriptStore = conversation.transcriptStore
        self.openWorkflowInbox = openWorkflowInbox
    }

    /// The draft. Reading it here does not make the view redraw as it changes;
    /// `ComposerScope` does that for the views that show it.
    var inputText: String {
        get { composer.draft.text }
        nonmutating set { composer.draft.text = newValue }
    }

    var mentionManager: MentionAutocompleteManager { composer.mentions }

    var hasAnyKey: Bool {
        secrets.hasAnthropicKey || secrets.hasOpenAIKey
            || secrets.hasOpenRouterKey || secrets.hasVercelAIGatewayKey || secrets.hasHuggingFaceKey
            || LocalLLMSettings.isConfigured()
    }

    @State private var artifactDockHeight: CGFloat = 280

    var body: some View {
        VStack(spacing: 0) {
            // Minimal header
            agentHeader

            Divider()

            SessionReadinessBanner(report: sessionReadiness.report)
            ChatListStatus(chatHistory: conversation.chatHistory)

            if let goal = conversation.activeSessionGoal {
                SessionGoalBannerView(goal: goal)
            }

            TranscriptView(
                transcript: transcriptStore,
                entries: conversation.entries,
                isProcessing: runtime.isProcessing,
                pipelineTrace: runtime.pipelineTrace,
                showsWelcome: conversation.entries.isEmpty && artifactManager.artifacts.isEmpty,
                rowSpacing: 8,
                contentPadding: EdgeInsets(top: 16, leading: 0, bottom: 16, trailing: 0),
                toolCallExpansion: runtime.toolCallExpansion,
                includeEntry: includeAgentTranscriptEntry,
                streamingMessage: conversation.tree.streamingMessage(for:),
                welcomeContent: {
                    agentWelcome
                        .padding(.top, 60)
                },
                messageContent: { chatEntry in
                    if !chatEntry.text.isEmpty || !chatEntry.isStreaming {
                        agentMessageView(chatEntry)
                    }
                },
                toolCallGroupContent: { ids, forcesDetail in
                    AgentToolCallGroupView(
                        store: transcriptStore,
                        ids: ids,
                        projectRoot: conversation.projectRoot,
                        expansion: runtime.toolCallExpansion,
                        forceSingleCallDetail: forcesDetail,
                        onApplyCodemodPreview: codemodTranscriptApplyHandler,
                        onRestoreToolCall: { conversation.restoreToolCall($0, mode: $1) },
                        onCancelCommand: { conversation.cancelToolCall(toolCallId: $0, handleID: $1) }
                    )
                        .padding(.horizontal, 20)
                        .transition(.opacity.animation(BurinMotion.standard))
                },
                compositionRunContent: { run in
                    CompositionRunView(run: run)
                        .padding(.horizontal, 20)
                        .transition(.opacity.animation(BurinMotion.standard))
                },
                supervisionEventContent: { event in
                    SupervisionEventView(event: event)
                        .padding(.horizontal, 20)
                        .transition(.opacity.animation(BurinMotion.standard))
                },
                handoffEventContent: { event in
                    HandoffEventView(event: event)
                        .padding(.horizontal, 20)
                        .transition(.opacity.animation(BurinMotion.standard))
                },
                subagentSuspensionContent: { entry in
                    SubagentSuspensionView(entry: entry)
                        .padding(.horizontal, 20)
                        .transition(.opacity.animation(BurinMotion.standard))
                },
                channelEmitContent: { entry in
                    ChannelEmitCardView(entry: entry)
                        .padding(.horizontal, 20)
                        .transition(.opacity.animation(BurinMotion.standard))
                },
                channelMatchContent: { entry in
                    ChannelMatchCardView(entry: entry)
                        .padding(.horizontal, 20)
                        .transition(.opacity.animation(BurinMotion.standard))
                },
                drainDecisionContent: { entry in
                    DrainDecisionCardView(entry: entry)
                        .padding(.horizontal, 20)
                        .transition(.opacity.animation(BurinMotion.standard))
                },
                projectionContent: { entry in
                    TranscriptProjectionCardView(entry: entry)
                        .padding(.horizontal, 20)
                        .transition(.opacity.animation(BurinMotion.standard))
                },
                compactionContent: { entry in
                    TranscriptCompactionCardView(entry: entry)
                        .padding(.horizontal, 20)
                        .transition(.opacity.animation(BurinMotion.standard))
                },
                reminderContent: { reminder in
                    if dismissedScopeAlertIDs.contains(reminder.id) {
                        EmptyView()
                    } else if let scopeAlert = ScopeAlertReminderContext(
                        reminder: reminder,
                        workspace: fileSystem.workspace ?? conversation.workspace
                    ) {
                        ScopeAlertActionBar(
                            context: scopeAlert,
                            onAddRoot: { presentScopeAlertAddRoot(scopeAlert) },
                            onReanchor: { presentScopeAlertReanchor(scopeAlert) },
                            onOpenInLocalWindow: { presentScopeAlertHandoff(scopeAlert) },
                            onIgnore: { dismissedScopeAlertIDs.insert(reminder.id) }
                        )
                        .padding(.horizontal, 20)
                        .transition(.opacity.animation(BurinMotion.standard))
                    } else {
                        ReminderChipView(reminder: reminder)
                            .padding(.horizontal, 20)
                            .transition(.opacity.animation(BurinMotion.standard))
                    }
                },
                progressContent: {
                    agentProcessingIndicator
                },
                activityContent: { trace in
                    PipelineTraceView(trace: trace, transcriptStore: transcriptStore, runUsage: runtime.pipelineRunUsage?.text(for: trace))
                        .padding(.horizontal, 20)
                }
            )

            // End-of-turn sitrep card (Harn v0.8.42+). Cleared at the
            // start of the next turn; renders nothing while the agent
            // is mid-turn or when SitrepSettings.enabled() is false.
            if let card = runtime.sitrepCard {
                SitrepCardView(card: card)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                    .transition(.opacity.animation(BurinMotion.standard))
            }

            // Pinned artifact dock at the bottom (only visible when artifacts exist)
            if !artifactManager.artifacts.isEmpty {
                Divider()
                artifactDock
            }

            Divider()

            // Image thumbnails
            if !attachedImages.isEmpty {
                imagePreviewStrip
            }

            if showsSteeringControls {
                steeringControlPanel
            }

            // Input area
            ComposerScope(composer) { agentInputArea }
        }
        .background(BurinColors.sectionBackground)
        .onAppear {
            isInputFocused = true
            deliverReadyProjectPrompt()
            auditTrailController.bind(toProjectRoot: fileSystem.rootPath)
            conversation.refreshSessionGoalBanner()
            if !sessionReadiness.hasEvaluated {
                let root = fileSystem.rootPath
                let testbenchSettings = TestbenchRunSettingsStore.shared
                testbenchSettings.configure(projectRoot: root)
                let modelSource = testbenchSettings.settings.mode.modelSource
                Task {
                    await sessionReadiness.refresh(
                        projectRoot: (root?.isEmpty == false) ? root : nil,
                        modelSource: modelSource
                    )
                }
            }
        }
        .onChange(of: fileSystem.rootPath) { _, newValue in
            auditTrailController.bind(toProjectRoot: newValue)
        }
        .onDrop(of: [.image, .fileURL], isTargeted: nil) { providers in
            handleDrop(providers: providers)
        }
        .onWindowCommand(.quickSteerCommand) { _ in
            presentQuickSteer()
        }
        .onWindowCommand(.focusAIChatInput) { notification in
            handleComposerNotification(notification)
        }
        .overlay(alignment: .topLeading) {
            quickSteerShortcutButton
        }
        .sheet(isPresented: $conversation.showPersonaManagerSheet) {
            PersonaManagerView(
                store: PersonaManagerStore(manager: conversation.personaManager),
                projectRootProvider: { fileSystem.rootPath }
            )
        }
        .sheet(item: $pendingAddRootRequest) { request in
            WorkspaceAddRootConfirmationSheet(
                request: request,
                onCancel: { pendingAddRootRequest = nil },
                onConfirm: { mode in confirmAddRootRequest(request, mode: mode) }
            )
        }
        .sheet(item: $pendingReanchorRequest) { request in
            WorkspaceReanchorConfirmationSheet(
                currentPath: fileSystem.workspace?.primary.path ?? conversation.projectRoot,
                request: request,
                onCancel: { pendingReanchorRequest = nil },
                onConfirm: { carryConversation, compactTranscript in
                    confirmReanchorRequest(
                        request,
                        carryConversation: carryConversation,
                        compactTranscript: compactTranscript
                    )
                }
            )
        }
        .turnRewindSheets(conversation: conversation, isPickerPresented: $isTurnRewindPickerPresented)
        .sheet(isPresented: $isQuickSteerPresented) {
            QuickSteerSheet(
                availableModes: conversation.availableQuickSteerModes,
                onCancel: { isQuickSteerPresented = false },
                onSubmit: { body, mode in
                    isQuickSteerPresented = false
                    conversation.sendQuickSteer(body: body, mode: mode)
                }
            )
        }
    }

    // MARK: - Processing Indicator

    private var agentProcessingIndicator: some View {
        VStack(spacing: 4) {
        HStack(spacing: 8) {
            ProgressView()
                .scaleEffect(0.6)
                .frame(width: 14, height: 14)

            if let progress = runtime.agentProgress {
                VStack(alignment: .leading, spacing: 2) {
                    Text(progress.description)
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                    if let modelName = progress.routedModelName {
                        Text(modelName)
                            .font(.burin(BurinFontSize.caption))
                            .foregroundColor(.gray.opacity(0.5))
                    }
                }
            } else {
                Text(L10n.AgentMode.thinkingEllipsis)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
            }

            agentHeartbeatChip

            Spacer()
        }
        .padding(.horizontal, 20)
        } // VStack
    }

    /// Long-running-session liveness chip (IDE parity for the TUI heartbeat,
    /// #2697). Ages `AgentProgress.lastActivityAt` so a quietly-working run is
    /// distinguished from a hung one: "nothing new for 24s" in the warning tint
    /// past ~20s, bold danger past ~90s.
    ///
    /// Renders nothing while the run is active. The processing row immediately
    /// to the left already says the agent is working, and a calm chip beside it
    /// only restated that — the "Thinking… working" pair from #6632/#6611.
    /// `HeartbeatViewState` owns every rule about when the chip has something to
    /// add. `TimelineView` re-evaluates the age each second even when no new
    /// event arrives.
    @ViewBuilder
    private var agentHeartbeatChip: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            if let chip = HeartbeatViewState.chip(for: runtime.agentProgress, now: context.date) {
                Text(chip.label)
                    .font(.burin(BurinFontSize.caption, weight: chip.lane.isBold ? .bold : .regular))
                    .foregroundColor(chip.lane.foregroundColor)
                    .accessibilityLabel(L10n.AgentMode.heartbeatAccessibility(chip.label))
            }
        }
    }

    private var showsSteeringControls: Bool {
        conversation.hasSteeringControlSurface
    }

    private var steeringControlPanel: some View {
        SteeringControlPanel(conversation: conversation, onQuickSteer: presentQuickSteer)
    }

    private func presentQuickSteer() {
        isQuickSteerPresented = true
    }

    private var quickSteerShortcutButton: some View {
        Button(action: presentQuickSteer, label: { EmptyView() })
            .buttonStyle(.plain)
            .keyboardShortcut("k", modifiers: [.command, .option])
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
    }

    // MARK: - Artifact Dock (pinned at bottom)

    private var artifactDock: some View {
        VStack(spacing: 0) {
            // Dock header with close-all button
            HStack(spacing: 8) {
                Image(systemName: "rectangle.split.2x1")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.accent.opacity(0.6))
                Text("Open files: \(artifactManager.artifacts.count)")
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .foregroundColor(.secondary)
                Spacer()
                                Button(action: { artifactManager.clearAll() }, label: {
                    Text(L10n.AgentMode.closeAll)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.gray)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(L10n.AgentMode.closeAll)
                .accessibilityLabel(L10n.AgentMode.closeAll)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(BurinColors.surfaceSubtle)

            // Artifact cards side-by-side
            HStack(spacing: 6) {
                ForEach(artifactManager.artifacts.prefix(4)) { artifact in
                    ArtifactCardView(
                        artifact: artifact,
                        onClose: { artifactManager.removeArtifact(id: artifact.id) },
                        onEdit: { newContent in
                            artifactManager.updateContent(id: artifact.id, content: newContent)
                            do {
                                try ProjectFile.write(
                                    newContent, to: artifact.filePath,
                                    by: .assistant(roots: conversation.editableRoots)
                                )
                            } catch {
                                agentModeSubviewsLogger.error(
                                    "Failed to persist artifact edit to \(artifact.filePath, privacy: .public): \(error.localizedDescription, privacy: .public)"
                                )
                            }
                        }
                    )
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
        .frame(height: artifactDockHeight)
        .background(BurinColors.sectionBackground)
    }

    // MARK: - Input Area

    private var agentInputArea: some View {
        VStack(spacing: 0) {
            // @ mention autocomplete popup
            MentionPopupView(manager: mentionManager) { idx in
                mentionManager.selectResult(at: idx, inputText: &inputText)
            }

            // Attached file/URL/path chips
            MentionChipsView(manager: mentionManager)

            // One row, bottom-aligned: the composer's height is set by the text
            // and nothing else. The send controls used to sit in a vertical
            // stack whose ~63pt intrinsic height the row had to match, leaving
            // roughly 45pt of empty tinted space above a single-line placeholder
            // — the first thing a new user looks at (#6611).
            HStack(alignment: .bottom, spacing: 10) {
                // Attachment buttons
                HStack(spacing: 4) {
                    Button(action: pasteImageFromClipboard) {
                        Image(systemName: "photo.badge.plus")
                            .font(.burin(BurinFontSize.subheadline))
                            .foregroundColor(.gray)
                    }
                    .buttonStyle(.plain)
                    .plainButtonHover()
                    .help("Paste image from clipboard (Cmd+V)")
                    .accessibilityLabel(L10n.LLMPanelExt.pasteImage)

                    if isProcessingAttachment {
                        ProgressView()
                            .controlSize(.small)
                            .help("Processing attachment...")
                            .accessibilityLabel("Processing attachment")
                    }
                }

                // Text input
                TextField(
                    "Ask anything... (@ to attach files, open files, edit code, run commands)",
                    text: composer.textBinding,
                    axis: .vertical
                )
                .font(.burin(BurinFontSize.subheadline))
                .textFieldStyle(.plain)
                .lineLimit(1...12)
                .focused($isInputFocused)
                .accessibilityIdentifier("agent-mode-composer-input")
                .disabled(!ComposerSendGate.canEditInput(
                    isProcessing: runtime.isProcessing,
                    canSteerActiveRun: conversation.canSteerActiveRun
                ))
                .onChange(of: inputText) {
                        mentionManager.checkForMention(in: inputText)
                        conversation.noteTyping(inputText)
                    }
                .onChange(of: isInputFocused) { mentionManager.isInputFocused = isInputFocused }
                .onAppear {
                    mentionManager.activate(
                        onSelectResult: { [self] in mentionManager.selectTopResult(inputText: &inputText) },
                        onSubmit: { [self] in sendMessage() },
                        onInsertNewline: { [self] in inputText += "\n" }
                    )
                }
                .onDisappear { mentionManager.deactivate() }
                .background(ComposerEscapeMonitor(context: ComposerEscapeMonitor.Context(
                    composerIsFocused: { isInputFocused },
                    paneIsFocused: { true },
                    popupOwnsEscape: { mentionManager.isVisible && !mentionManager.results.isEmpty },
                    isProcessing: { runtime.isProcessing || conversation.admittingTurn },
                    composerIsEmpty: { inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty },
                    stopTurn: { stopAgent() },
                    openRewind: { isTurnRewindPickerPresented = conversation.canPresentTurnRewindPicker() }
                )).allowsHitTesting(false))

                SessionInputsButton(controller: conversation.sessionInputs)
                AssistantAccessPicker(conversation: conversation)

                // Send controls, laid out along the row rather than stacked. The
                // send button's tooltip names the submit key, so no hint text.
                ComposerSendControls(
                    isProcessing: runtime.isProcessing,
                    canSend: canSend,
                    canSteerActiveRun: conversation.canSteerActiveRun,
                    submitHint: mentionManager.submitMode.sendShortcut,
                    sendAccentColor: conversation.chatMode.accentColor,
                    onSend: sendMessage,
                    onStop: stopAgent
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            // A visible edge so the field reads as somewhere to type rather than
            // an unfinished region of the panel.
            .background(
                RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                    .fill(BurinColors.sectionBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                    .stroke(Color.secondary.opacity(0.22))
            )
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .background(BurinColors.surfaceSubtle)
    }

    private var imagePreviewStrip: some View {
        ImageAttachmentStrip(images: $attachedImages, horizontalPadding: 16)
    }

    private func handleComposerNotification(_ notification: Notification) {
        if let target = notification.object as? ConversationManager, target !== conversation { return }
        isInputFocused = true
        if let id = notification.userInfo?[AssistiveCommandUserInfoKey.queuedProjectPromptID] as? UUID {
            deliverReadyProjectPrompt(expectedID: id)
            return
        }
        if let inserted = notification.userInfo?[AssistiveCommandUserInfoKey.insertText] as? String,
           inputText.isEmpty || notification.userInfo?[AssistiveCommandUserInfoKey.onlyIfEmpty] as? Bool != true {
            let append = notification.userInfo?[AssistiveCommandUserInfoKey.appendText] as? Bool ?? true
            inputText = append && !inputText.isEmpty ? inputText + "\n" + inserted : inserted
        }
        if notification.userInfo?[AssistiveCommandUserInfoKey.submit] as? Bool == true {
            if notification.userInfo?[AssistiveCommandUserInfoKey.submitSynchronously] as? Bool == true {
                sendMessage()
                return
            }
            DispatchQueue.main.async { sendMessage() }
        }
    }

    private func deliverReadyProjectPrompt(expectedID: UUID? = nil) {
        guard conversation.readyProjectPrompt != nil else { return }
        if let draft = EditorAutomationSettings.projectBindingDraftControl {
            inputText = draft
            sendMessage()
        }
        guard let prompt = conversation.takeReadyProjectPrompt(expectedID: expectedID) else { return }
        EditorAutomationSettings.recordProjectBindingControl("delivered", value: inputText)
        guard conversation.hasProjectOpen else {
            inputText = prompt
            sendMessage()
            return
        }
        conversation.sendMessage(prompt)
    }

}
