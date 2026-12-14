// LLMPanelView+Input.swift
// Message submission and image attachment helpers.

import SwiftUI
import BurinCore
import os

extension LLMPanelView {
    var composerSendActions: some View {
        HStack(spacing: 2) {
            SessionInputsButton(controller: conversation.sessionInputs)
            AssistantAccessPicker(conversation: conversation)
            ComposerSendControls(
                isProcessing: runtime.isProcessing,
                canSend: canSend,
                canSteerActiveRun: conversation.canSteerActiveRun,
                submitHint: mentionManager.submitMode.sendShortcut,
                sendAccentColor: conversation.chatMode.accentColor,
                onSend: { sendMessage() },
                onStop: { conversation.cancelCurrentOperation() }
            )
        }
    }

    var composerEscapeContext: ComposerEscapeMonitor.Context {
        ComposerEscapeMonitor.Context(
            composerIsFocused: { isInputFocused },
            // The focused pane claims Escape when its composer has lost focus;
            // a nested pane asks its enclosing workspace.
            paneIsFocused: {
                if let isFocusedPane { return isFocusedPane() }
                return !showsSideChatWorkspace
                    || paneWorkspace.panes.first(where: \.isPrimary)?.id == paneWorkspace.focusedPaneID
            },
            popupOwnsEscape: { mentionManager.isVisible && !mentionManager.results.isEmpty },
            isProcessing: { runtime.isProcessing || conversation.admittingTurn },
            composerIsEmpty: { inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty },
            stopTurn: { conversation.cancelCurrentOperation() },
            openRewind: { isTurnRewindPickerPresented = conversation.canPresentTurnRewindPicker() }
        )
    }

    func sendMessage() {
        guard !conversation.hasDeferredProjectPrompt else {
            EditorAutomationSettings.recordProjectBindingControl("rejected", value: inputText)
            return
        }
        var text = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        if conversation.openingWorkspace != nil {
            guard attachedImages.isEmpty,
                  conversation.deferPromptForOpeningWorkspace(text + mentionManager.buildAttachmentText()) else { return }
            mentionManager.clearAttachments()
            inputText = ""
            return
        }
        guard conversation.hasProjectOpen else {
            // The draft stays in the composer unless its project folder opens.
            guard !text.isEmpty, !runtime.isProcessing else { return }
            if NewProjectFolder.startAgentTask(prompt: text, access: conversation.assistantAccess) {
                inputText = ""
            }
            return
        }
        guard conversation.isConfigured else { return }
        guard conversation.canSubmitComposerMessage else { return }

        if runtime.isProcessing {
            guard conversation.canSteerActiveRun else { return }
            let submission = ComposerSubmission.route(
                text: text,
                hasAttachedImages: !attachedImages.isEmpty,
                isAgentRunning: true
            )
            guard case .message(let steeringText) = submission else { return }

            voiceDictation.stop(discardTranscript: true)
            text = steeringText + mentionManager.buildAttachmentText()
            mentionManager.clearAttachments()
            inputText = ""
            mentionManager.isVisible = false
            conversation.sendMessage(text)
            return
        }

        // Empty input with existing conversation = "continue"
        if text.isEmpty {
            guard !conversation.entries.isEmpty else { return }
            text = L10n.LLMPanelExt.continueWhereLeftOff
        }
        voiceDictation.stop(discardTranscript: true)

        // Attach file/URL contents for @ mentions
        text += mentionManager.buildAttachmentText()
        mentionManager.clearAttachments()

        inputText = ""
        mentionManager.isVisible = false

        if !attachedImages.isEmpty {
            let images = attachedImages
            attachedImages.removeAll()
            dispatchOrSend(text: text, images: images)
        } else {
            dispatchOrSend(text: text, images: [])
        }
    }

    func insertPromptLibrarianFragment(_ notification: Notification) {
        guard paneID == nil,
              let body = notification.userInfo?[PromptLibrarianInjectionUserInfoKey.body] as? String else {
            return
        }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            inputText = trimmed
        } else {
            inputText += "\n\n\(trimmed)"
        }
        focusInputIfNotificationTargetsThisPane(notification)
    }

    /// Paste image from clipboard
    func pasteImageFromClipboard() {
        isProcessingAttachment = true
        DispatchQueue.global(qos: .userInitiated).async {
            let pasteboard = NSPasteboard.general
            let types = pasteboard.types ?? []
            var result: Data?
            if types.contains(.png), let data = pasteboard.data(forType: .png) {
                result = data
            } else if types.contains(.tiff), let data = pasteboard.data(forType: .tiff),
                      let image = NSImage(data: data),
                      let tiffData = image.tiffRepresentation,
                      let bitmapRep = NSBitmapImageRep(data: tiffData),
                      let pngData = bitmapRep.representation(using: .png, properties: [:]) {
                result = pngData
            }
            DispatchQueue.main.async {
                if let data = result { self.attachedImages.append(data) }
                self.isProcessingAttachment = false
            }
        }
    }

    // MARK: - Image Drag & Drop

    // MARK: - Provider helpers

    func isProviderConfigured(_ provider: LLMProviderType) -> Bool {
        // Prefer this panel's live probe state for the local backends (it can
        // be fresher than the persisted flag the shared status reads); defer
        // to the shared source of truth for everything else so the panel and
        // the agent-header picker never disagree.
        switch provider {
        case .ollama: return ollamaAvailable ?? ModelProviderStatus.isConfigured(.ollama)
        case .llamacpp: return llamacppAvailable ?? ModelProviderStatus.isConfigured(.llamacpp)
        default: return ModelProviderStatus.isConfigured(provider)
        }
    }

    /// SF Symbol icon for each provider (used as placeholder until brand logos are approved)
    static func providerIcon(_ provider: LLMProviderType) -> String {
        provider.iconName
    }

    /// Strip redundant suffixes from model names for cleaner display.
    /// Ollama models have "(local)" appended — the section header already says "Ollama (local)".
    static func cleanModelName(_ name: String, provider: LLMProviderType) -> String {
        if provider == .ollama || provider == .local {
            return name.replacingOccurrences(of: " (local)", with: "")
        }
        return name
    }

    /// Add a provider suffix when multiple models collapse to the same display name.
    static func displayModelName(_ model: LLMModel, among models: [LLMModel]) -> String {
        let cleaned = cleanModelName(model.name, provider: model.provider)
        let duplicateCount = models.filter {
            cleanModelName($0.name, provider: $0.provider) == cleaned
        }.count
        guard duplicateCount > 1 else { return cleaned }
        return "\(cleaned) (\(model.provider.rawValue))"
    }

    // MARK: - Image Drag & Drop

    func handleImageDrop(providers: [NSItemProvider]) -> Bool {
        var handled = false
        for provider in providers {
            if provider.canLoadObject(ofClass: NSImage.self) {
                isProcessingAttachment = true
                provider.loadObject(ofClass: NSImage.self) { item, _ in
                    guard let image = item as? NSImage,
                          let tiff = image.tiffRepresentation,
                          let rep = NSBitmapImageRep(data: tiff),
                          let png = rep.representation(using: .png, properties: [:]) else {
                        DispatchQueue.main.async { self.isProcessingAttachment = false }
                        return
                    }
                    DispatchQueue.main.async {
                        self.attachedImages.append(png)
                        self.isProcessingAttachment = false
                    }
                }
                handled = true
            }
            if provider.hasItemConformingToTypeIdentifier("public.file-url") {
                isProcessingAttachment = true
                provider.loadItem(forTypeIdentifier: "public.file-url", options: nil) { item, _ in
                    guard let data = item as? Data,
                          let url = URL(dataRepresentation: data, relativeTo: nil) else {
                        DispatchQueue.main.async { self.isProcessingAttachment = false }
                        return
                    }
                    let ext = url.pathExtension.lowercased()
                    guard ["png", "jpg", "jpeg", "gif", "webp", "bmp", "tiff"].contains(ext) else {
                        DispatchQueue.main.async { self.isProcessingAttachment = false }
                        return
                    }
                    guard let imageData = try? Data(contentsOf: url),
                          let image = NSImage(data: imageData),
                          let tiff = image.tiffRepresentation,
                          let rep = NSBitmapImageRep(data: tiff),
                          let png = rep.representation(using: .png, properties: [:]) else {
                        DispatchQueue.main.async { self.isProcessingAttachment = false }
                        return
                    }
                    DispatchQueue.main.async {
                        self.attachedImages.append(png)
                        self.isProcessingAttachment = false
                    }
                }
                handled = true
            }
        }
        return handled
    }
}
