//
//  AgentModeView+StreamActions.swift
//  burin
//

import SwiftUI
import BurinCore

// MARK: - AgentModeView Stream Building & Actions

extension AgentModeView {
    @ViewBuilder
    func agentMessageView(_ entry: ChatEntry) -> some View {
        if entry.kind == .plannerPlan || entry.kind == .plannerQuestion {
            ChatEntryView(
                entry: entry,
                projectRoot: conversation.projectRoot,
                pendingPlannerQuestionID: conversation.pendingPlannerQuestion?.id,
                plannerActionsAllowed: conversation.canChangeAssistantAccess,
                onSubmitPlannerAnswer: { id, answer in conversation.submitPlannerAnswer(entryID: id, answer: answer) },
                onSkipPlannerQuestion: { id in conversation.submitPlannerAnswer(entryID: id, answer: nil) },
                onApprovePlannerPlan: { id in conversation.approvePlannerPlan(entryID: id) },
                onAskPlannerPlanChanges: { id, changes in conversation.askForPlannerPlanChanges(entryID: id, changeRequest: changes) },
                onDiscardPlannerPlan: { id in conversation.discardPlannerPlan(entryID: id) }
            )
            .padding(.horizontal, 20)
        } else {
            AgentMessageBubble(
                entry: entry,
                missingReply: conversation.missingReply(to: entry),
                onRetryUnsent: conversation.canRetry(entry) ? { conversation.retryLastResponse() } : nil,
                retries: conversation.offersRetry(at: entry) ? conversation : nil
            )
        }
    }

    func includeAgentTranscriptEntry(_ entry: ChatEntry) -> Bool {
        let hasTraceSummary = runtime.pipelineTrace != nil
        if hasTraceSummary && entry.stream != .conversation && entry.kind != .assistantText {
            return false
        }
        if !debugModeEnabled && entry.isInternalStep {
            return false
        }
        return true
    }

    // MARK: - Actions

    var codemodTranscriptApplyHandler: ((ToolCallEntry, RuleCodemodResult) -> Void)? {
        guard !runtime.isProcessing else { return nil }
        return { entry, result in
            conversation.requestCodemodApplyFromTranscript(entry: entry, result: result)
        }
    }

    var canSend: Bool {
        guard conversation.canSubmitComposerMessage else { return false }
        let hasText = !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // With no project open, sending starts a new project from the text.
        let hasSendableDraft = runtime.isProcessing
            ? conversation.canSteerActiveRun && hasText
            : hasText || (conversation.hasProjectOpen && !attachedImages.isEmpty)
        return ComposerSendGate.canSend(
            isProcessing: runtime.isProcessing,
            hasDraft: hasSendableDraft,
            readinessHasEvaluated: sessionReadiness.hasEvaluated,
            readinessBlocks: ComposerSendGate.readinessBlocksSend(
                hasEvaluated: sessionReadiness.hasEvaluated,
                report: sessionReadiness.report
            )
        )
    }

    func sendMessage() {
        guard !conversation.hasDeferredProjectPrompt else {
            EditorAutomationSettings.recordProjectBindingControl("rejected", value: inputText)
            return
        }
        if conversation.openingWorkspace != nil {
            guard attachedImages.isEmpty,
                  conversation.deferPromptForOpeningWorkspace(inputText + mentionManager.buildAttachmentText()) else { return }
            mentionManager.clearAttachments()
            inputText = ""
            return
        }
        guard conversation.hasProjectOpen else {
            // The draft stays in the composer unless its project folder opens.
            let text = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !runtime.isProcessing else { return }
            if NewProjectFolder.startAgentTask(prompt: text, access: conversation.assistantAccess) {
                inputText = ""
            }
            return
        }
        guard conversation.canSubmitComposerMessage else { return }
        let submission = ComposerSubmission.route(
            text: inputText,
            hasAttachedImages: !attachedImages.isEmpty,
            isAgentRunning: runtime.isProcessing
        )
        guard submission != .ignore else { return }
        inputText = ""

        switch submission {
        case .ignore:
            return
        case .message(let text):
            // `ConversationManager` owns the mid-run decision: it injects this
            // as steering while a turn is in flight and starts a new turn
            // otherwise. Agent mode used to pre-empt it here with a cancel.
            conversation.sendMessage(withMentionAttachments(text))
        case .messageWithImages(let text):
            let images = attachedImages
            attachedImages.removeAll()
            conversation.sendMessageWithImages(withMentionAttachments(text), images: images)
        }
    }

    /// Stop the running turn. This is the only cancel in agent mode; the
    /// composer's keyboard submit steers instead.
    func stopAgent() {
        conversation.cancelCurrentOperation()
    }

    /// Fold the @-mention attachment text into the outgoing message and clear
    /// the picker, which every route does identically.
    private func withMentionAttachments(_ text: String) -> String {
        let combined = text + mentionManager.buildAttachmentText()
        mentionManager.clearAttachments()
        mentionManager.isVisible = false
        return combined
    }

    func pasteImageFromClipboard() {
        isProcessingAttachment = true
        DispatchQueue.global(qos: .userInitiated).async {
            let pasteboard = NSPasteboard.general
            var result: Data?
            if let data = pasteboard.data(forType: .tiff),
               let image = NSImage(data: data),
               let pngData = image.tiffRepresentation.flatMap({ NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }) {
                result = pngData
            } else if let data = pasteboard.data(forType: .png) {
                result = data
            }
            DispatchQueue.main.async {
                if let data = result { attachedImages.append(data) }
                isProcessingAttachment = false
            }
        }
    }

    func handleDrop(providers: [NSItemProvider]) -> Bool {
        var handled = false
        for provider in providers where provider.canLoadObject(ofClass: NSImage.self) {
            isProcessingAttachment = true
            provider.loadObject(ofClass: NSImage.self) { item, _ in
                guard let image = item as? NSImage,
                      let tiff = image.tiffRepresentation,
                      let rep = NSBitmapImageRep(data: tiff),
                      let png = rep.representation(using: .png, properties: [:]) else {
                    DispatchQueue.main.async { isProcessingAttachment = false }
                    return
                }
                DispatchQueue.main.async {
                    attachedImages.append(png)
                    isProcessingAttachment = false
                }
            }
            handled = true
        }
        return handled
    }

    func formatTokenCount(_ count: Int) -> String {
        CostCalculator.formatTokenCount(count)
    }
}
