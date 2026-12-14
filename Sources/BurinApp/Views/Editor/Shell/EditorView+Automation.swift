//
//  EditorView+Automation.swift
//  BurinApp
//
//  Real-app UI smoke helpers: configure a deterministic mock provider and submit
//  a prompt through the same composer notification path as the first-run demo.
//

import Foundation
import os
import BurinCore

private let editorViewAutomationLogger = Logger(subsystem: "com.burin.code", category: "EditorAutomation")

extension EditorView {
    func submitAutomationPromptOnProjectOpen(_ workspace: Workspace?) {
        guard EditorAutomationSettings.promptOnProjectOpen,
              !EditorAutomationRuntime.promptSubmitStarted,
              let workspace,
              let prompt = EditorAutomationSettings.prompt else { return }
        if let fixturePath = EditorAutomationSettings.mockFixturePath {
            TestbenchRunSettingsStore.shared.configure(projectRoot: workspace.primary.path)
            TestbenchRunSettingsStore.shared.setMode(.mock)
            TestbenchRunSettingsStore.shared.setMockFixturePath(fixturePath)
        }
        showLLMPanel = true
        guard conversation.deferPromptForOpeningWorkspace(prompt) else { return }
        EditorAutomationRuntime.markPromptSubmitStarted(owner: conversation)
        EditorAutomationRuntime.ensureHeartbeatPublisher(owner: conversation) { [self] in
            writeAutomationSnapshot()
        }
        EditorAutomationRuntime.markPromptSubmitted()
        startAutomationApprovalResponder()
        startAutomationSteerIfNeeded()
    }

    func publishAutomationSnapshot() {
        guard EditorAutomationSettings.isEnabled else { return }

        // If chrome observers publish before workspace-change bootstrap finishes,
        // heal by starting heartbeat/prompt as soon as the project is open.
        if let rootPath = fileSystem.rootPath {
            EditorAutomationRuntime.ensureHeartbeatPublisher(owner: conversation) { [self] in
                writeAutomationSnapshot()
            }
            startAutomationPromptIfNeeded(projectPath: rootPath)
        }

        writeAutomationSnapshot()
    }

    private func writeAutomationSnapshot() {
        guard EditorAutomationRuntime.canPublishSnapshot(owner: conversation) else { return }
        let prompt = EditorAutomationSettings.prompt
        let fixtureOwnedNeedle = EditorAutomationSettings.fixtureOwnedReplyNeedle()
        let userTurn = conversation.entries.first(where: { entry in
            entry.kind == .userMessage && (prompt == nil || entry.text.contains(prompt!))
        })
        let userTurnCount = conversation.entries.filter { $0.kind == .userMessage }.count
        EditorAutomationSettings.recordProjectBindingControl("userTurnCount", value: String(userTurnCount))
        // Fixture-owned text, not the env marker the harness can mint.
        let assistantReplyObserved = conversation.entries.contains { entry in
            entry.kind == .assistantText
                && fixtureOwnedNeedle.map { entry.text.contains($0) } == true
        }
        let visibleAssistantReplyObserved = conversation.entries.contains { entry in
            entry.isAssistantReply
                && !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !entry.text.contains("<done>")
                && !entry.text.contains("##DONE##")
        }
        if let notice = conversation.entries.last(where: { $0.notice != nil }) {
            EditorAutomationSettings.recordProjectBindingControl("turnOutcomeNotice", value: notice.text)
        }
        let turnOutcomeNoticeVisible = conversation.entries.contains { entry in
            entry.notice != nil
                && !entry.text.isEmpty
                && LLMPanelView.panelShows(
                    entry,
                    isProcessing: conversation.isProcessing,
                    hasPipelineTrace: conversation.pipelineTrace != nil,
                    debugMode: conversation.debugMode
                )
        }
        // Durable append + agent-loop start are the smoke's Harn-received signal:
        // the mock fixture is installed inside the Harn VM, so an assistant reply
        // (or in-flight processing after a persisted user turn) proves the turn
        // crossed the host → Harn boundary.
        let harnTurnStarted = conversation.isProcessing
            || assistantReplyObserved
            || conversation.entries.contains(where: {
                $0.kind == .assistantText || $0.kind == .toolCall || $0.kind == .thinkingStep
            })
        let streamingMetrics = StreamingPresentationDiagnostics.snapshot()

        EditorAutomationSettings.writeSnapshot(
            EditorAutomationSnapshot(
                engine: NativeEditorRuntime.snapshotIdentifier,
                fileTreeVisible: true,
                tabBarVisible: true,
                worktreePickerVisible: WorktreePickerModel.shouldShowPicker(for: gitService.worktrees),
                editorVisible: selectedFilePath != nil,
                llmPanelVisible: showLLMPanel,
                terminalVisible: showTerminal,
                rootPath: fileSystem.rootPath,
                selectedFilePath: selectedFilePath,
                openTabCount: openTabPaths.count,
                mainActorHeartbeat: EditorAutomationRuntime.mainActorHeartbeat,
                accessibilityProbeSequence: EditorAutomationRuntime.accessibilityProbeSequence,
                accessibilityProbeLatencyMs: EditorAutomationRuntime.accessibilityProbeLatencyMs,
                accessibilityWindowReachable: EditorAutomationRuntime.accessibilityWindowReachable,
                streamingReceivedChunkCount: streamingMetrics.receivedChunkCount,
                streamingFlushCount: streamingMetrics.flushCount,
                streamingMaxBufferedChunkCount: streamingMetrics.maxBufferedChunkCount,
                syntheticStreamingBurst: EditorAutomationSettings.syntheticStreamingBurst,
                promptConfigured: prompt != nil,
                mockFixtureConfigured: EditorAutomationSettings.mockFixturePath != nil,
                promptSubmitted: EditorAutomationRuntime.promptSubmitted,
                cancelRequested: EditorAutomationRuntime.cancelRequested,
                userTurnPersisted: userTurn != nil,
                harnTurnStarted: harnTurnStarted,
                assistantReplyObserved: assistantReplyObserved,
                visibleAssistantReplyObserved: visibleAssistantReplyObserved,
                turnOutcomeNoticeVisible: turnOutcomeNoticeVisible,
                isProcessing: conversation.isProcessing,
                replyMarker: prompt == nil ? nil : EditorAutomationSettings.replyMarker,
                automationFilePath: EditorAutomationSettings.filePath,
                automationTurns: EditorAutomationRuntime.turns,
                conversationOwnerID: String(describing: ObjectIdentifier(conversation)),
                submittedOwnerID: EditorAutomationRuntime.submittedOwnerID,
                draftConversationID: conversation.draftConversationID.uuidString,
                activeConversationID: ChatHistoryService.shared.activeConversationId?.uuidString,
                runRecordPath: conversation.currentRunRecordPath,
                canonicalSessionID: conversation.representedSessionID
            )
        )
    }

    func applyAutomationBootstrapIfNeeded() {
        guard EditorAutomationSettings.isEnabled else { return }

        if fileSystem.rootPath == nil, let projectPath = EditorAutomationSettings.projectPath {
            editorViewAutomationLogger.info("UI automation opening project \(projectPath, privacy: .public)")
            fileSystem.openFolder(at: projectPath)
            return
        }
        if let tab = EditorAutomationSettings.sidebarTab, projectSidebarTab != tab {
            projectSidebarTab = tab
        }

        guard let targetFilePath = EditorAutomationSettings.filePath,
              let rootPath = fileSystem.rootPath
        else {
            publishAutomationSnapshot()
            return
        }

        let standardizedTarget = (targetFilePath as NSString).standardizingPath
        let standardizedSelected = selectedFilePath.map { ($0 as NSString).standardizingPath }
        if standardizedSelected != standardizedTarget {
            openFile(at: standardizedTarget)
            selectedFilePath = standardizedTarget
        }

        EditorAutomationRuntime.ensureHeartbeatPublisher(owner: conversation) { [self] in
            writeAutomationSnapshot()
        }

        startAutomationPromptIfNeeded(projectPath: rootPath)
        writeAutomationSnapshot()
    }

    private func startAutomationApprovalResponder() {
        guard let approved = EditorAutomationSettings.approvalDecision,
              let logPath = EditorAutomationSettings.approvalLogPath
        else {
            return
        }
        let queue = conversation.approvalQueue
        let decision = AgentToolApprovalDecision(
            approved: approved,
            reason: approved ? "approved by UI automation" : "denied by UI automation"
        )
        Task {
            var answered = Set<String>()
            for await pending in await queue.subscribe() {
                for item in pending where answered.insert(item.id).inserted {
                    EditorAutomationSettings.appendApprovalRecord(item.request, approved: approved, path: logPath)
                    await queue.resolve(id: item.id, decision: decision)
                }
            }
        }
    }

    private func startAutomationPromptIfNeeded(projectPath: String) {
        guard let prompt = EditorAutomationSettings.prompt,
              !EditorAutomationRuntime.promptSubmitStarted
        else {
            return
        }

        EditorAutomationRuntime.markPromptSubmitStarted(owner: conversation)
        EditorAutomationRuntime.ensureHeartbeatPublisher(owner: conversation) { [self] in
            writeAutomationSnapshot()
        }
        editorViewAutomationLogger.info("UI automation preparing deterministic prompt submit")

        if let fixturePath = EditorAutomationSettings.mockFixturePath {
            TestbenchRunSettingsStore.shared.configure(projectRoot: projectPath)
            TestbenchRunSettingsStore.shared.setMode(.mock)
            TestbenchRunSettingsStore.shared.setMockFixturePath(fixturePath)
        }

        showLLMPanel = true
        conversation.chatMode = .agent
        // Bypass provider-key gating: the smoke installs a deterministic mock
        // fixture through TestbenchRunSettingsStore / BURIN_LLM_MOCK_PATH.
        conversation.configure(apiKey: "ui-smoke-mock", workspace: Workspace(primaryPath: projectPath))
        startAutomationApprovalResponder()
        // Turn checkpoints bind to ChatHistoryService.activeConversationId.
        if ChatHistoryService.shared.activeConversationId == nil {
            ChatHistoryService.shared.createConversation(title: "UI smoke")
        }

        // Retry the composer notification until the panel has mounted and the
        // durable user turn is observed (or we give up). Only one submit is
        // posted; later attempts wait for persistence instead of re-sending.
        scheduleAutomationPromptSubmit(prompt: prompt, attempt: 0)
    }

    private func scheduleAutomationPromptSubmit(prompt: String, attempt: Int) {
        let delaySeconds = 0.35 + (0.25 * Double(min(attempt, 8)))
        DispatchQueue.main.asyncAfter(deadline: .now() + delaySeconds) { [self] in
            if conversation.entries.contains(where: {
                $0.kind == .userMessage && $0.text.contains(prompt)
            }) {
                EditorAutomationRuntime.markPromptSubmitted()
                writeAutomationSnapshot()
                startAutomationFollowUpsIfNeeded(prompt: prompt)
                startAutomationSteerIfNeeded()
                return
            }

            guard attempt < 40 else {
                editorViewAutomationLogger.error("UI automation prompt submit gave up after \(attempt) attempts")
                writeAutomationSnapshot()
                return
            }

            showLLMPanel = true
            if !EditorAutomationRuntime.promptSubmitted {
                // Commands run only in an approved-plan turn, so an approval
                // smoke submits with the authority a plan approval grants.
                if EditorAutomationSettings.approvalDecision != nil {
                    conversation.pendingPlanApproval = true
                }
                EditorAutomationRuntime.submitTurn(prompt, freshRuntime: true, conversation: conversation)
                EditorAutomationRuntime.markPromptSubmitted()
                editorViewAutomationLogger.info("UI automation posted composer submit attempt \(attempt)")
                if EditorAutomationSettings.cancelAfterSubmit {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [self] in
                        Task { @MainActor in
                            await cancelAutomationTurnAfterCheckpointStarts()
                        }
                    }
                }
            }
            writeAutomationSnapshot()
            if !EditorAutomationSettings.cancelAfterSubmit {
                scheduleAutomationPromptSubmit(prompt: prompt, attempt: attempt + 1)
            }
        }
    }

    /// Sends each follow-up once the previous turn has settled. A turn has
    /// settled when its user message is persisted and processing has stopped.
    private func startAutomationFollowUpsIfNeeded(prompt: String) {
        let count = EditorAutomationSettings.followUpCount
        guard count > 0, !EditorAutomationSettings.cancelAfterSubmit,
              !EditorAutomationRuntime.followUpsStarted else { return }
        EditorAutomationRuntime.markFollowUpsStarted()
        Task { @MainActor in
            for index in 1...count {
                guard await waitForAutomationTurnToSettle() else {
                    editorViewAutomationLogger.error("UI automation follow-up \(index) gave up waiting for the previous turn")
                    writeAutomationSnapshot()
                    return
                }
                EditorAutomationRuntime.recordTurnSettled()
                let fresh = EditorAutomationSettings.alternateFreshRuntime && index % 2 == 0
                if fresh { conversation.workspaceRuntime.retire() }
                let text = EditorAutomationSettings.followUpText(firstPrompt: prompt, index: index)
                EditorAutomationRuntime.submitTurn(text, freshRuntime: fresh, conversation: conversation)
                writeAutomationSnapshot()
            }
            if await waitForAutomationTurnToSettle() { EditorAutomationRuntime.recordTurnSettled() }
            writeAutomationSnapshot()
        }
    }

    /// Types the steer while the first turn runs, once the agent shows its
    /// first activity, through the same composer submit a person uses.
    private func startAutomationSteerIfNeeded() {
        guard let steer = EditorAutomationSettings.steerPrompt,
              !EditorAutomationRuntime.steerStarted else { return }
        EditorAutomationRuntime.markSteerStarted()
        Task { @MainActor in
            let deadline = Date().addingTimeInterval(120)
            while Date() < deadline, !conversation.entries.contains(where: { $0.kind != .userMessage }) {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            guard conversation.isProcessing else {
                editorViewAutomationLogger.error("UI automation steer found no running turn")
                return
            }
            NotificationCenter.default.post(
                name: .focusAIChatInput,
                object: nil,
                userInfo: [
                    AssistiveCommandUserInfoKey.insertText: steer,
                    AssistiveCommandUserInfoKey.appendText: false,
                    AssistiveCommandUserInfoKey.submit: true
                ]
            )
            editorViewAutomationLogger.info("UI automation posted mid-turn steer")
            writeAutomationSnapshot()
        }
    }

    private func waitForAutomationTurnToSettle() async -> Bool {
        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            if EditorAutomationRuntime.submittedTurnHasSettled(in: conversation) { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }

    private func cancelAutomationTurnAfterCheckpointStarts() async {
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            // Wait until beginMessageExecution has entered the pre-turn
            // checkpoint path (isProcessing flips true before capture).
            if conversation.isProcessing {
                conversation.cancelCurrentOperation()
                EditorAutomationRuntime.markCancelRequested()
                publishAutomationSnapshot()
                return
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}
