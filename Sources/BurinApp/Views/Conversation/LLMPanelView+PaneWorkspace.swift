//
//  LLMPanelView+PaneWorkspace.swift
//  burin
//
//  Tiled multi-agent workspace rendering for LLMPanelView.
//

import Foundation
import SwiftUI

extension LLMPanelView {
    var effectivePaneID: UUID? {
        paneID ?? paneWorkspace.visiblePanes.first?.id
    }

    var paneWorkspaceBody: some View {
        VStack(spacing: 0) {
            paneWorkspaceToolbar
            Divider()
            tiledPaneLayout
                // Only the toolbar is beside the window buttons.
                .environment(\.windowButtonSpace, 0)
        }
    }

    private var paneWorkspaceToolbar: some View {
        let usage = paneWorkspace.usageSummary(costUSD: costTracker.sessionCostUSD)
        return HStack(spacing: 8) {
            Picker("Agent pane layout", selection: Binding(
                get: { paneWorkspace.layoutPreset },
                set: { paneWorkspace.applyLayoutPreset($0, makePane: makeBlankPane(index:)) }
            )) {
                ForEach(AgentPaneLayoutPreset.allCases) { preset in
                    Label(preset.displayName, systemImage: preset.systemImage)
                        .tag(preset)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 270)
            .accessibilityLabel("Agent pane layout")

            Menu {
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
                Label(paneWorkspace.isolationTier.shortName, systemImage: paneWorkspace.isolationTier.systemImage)
                    .labelStyle(.titleAndIcon)
                    .chromeIcon()
            }
            .chromeIconMenu()
            .menuIndicator(.visible)
            .help("Pane isolation")
            .accessibilityLabel("Pane isolation")

            Button(action: { paneWorkspace.cancelAllRunningPanes() }, label: {
                Image(systemName: "pause.circle.fill")
                    .font(.burin(BurinFontSize.bodyLarge))
                    .foregroundStyle(usage.runningPaneCount > 0 ? .orange : .secondary)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .disabled(usage.runningPaneCount == 0)
            .help("Pause all panes")
            .accessibilityLabel("Pause all panes")

            if usage.hasUsage || usage.paneCount > 1 {
                Text(workspaceUsageText(usage))
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            Spacer(minLength: 8)

            Button(action: { paneWorkspace.appendPane(makeBlankPane(index: paneWorkspace.panes.count + 1)) }, label: {
                Image(systemName: "plus")
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    .foregroundStyle(.secondary)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .disabled(paneWorkspace.panes.count >= AgentPaneLayoutPreset.twoByTwo.paneCount)
            .help("Add agent pane")
            .accessibilityLabel("Add agent pane")
        }
        .padding(.horizontal, 10)
        .workbenchHeader()
        .borderBottom()
    }

    @ViewBuilder
    private var tiledPaneLayout: some View {
        let panes = paneWorkspace.visiblePanes
        switch paneWorkspace.layoutPreset {
        case .single:
            if let pane = panes.first {
                agentPaneContainer(pane)
            }
        case .twoByOne, .threeByOne:
            HSplitView {
                ForEach(panes) { pane in agentPaneContainer(pane) }
            }
        case .twoByTwo:
            HSplitView {
                VSplitView {
                    ForEach(Array(panes.prefix(2))) { pane in agentPaneContainer(pane) }
                }
                VSplitView {
                    ForEach(Array(panes.dropFirst(2).prefix(2))) { pane in agentPaneContainer(pane) }
                }
            }
        }
    }

    private func agentPaneContainer(_ pane: AgentPaneSession) -> some View {
        VStack(spacing: 0) {
            paneTitleBar(pane)
            paneContent(pane)
        }
        .frame(minWidth: 300, minHeight: 260)
        .overlay {
            if paneWorkspace.focusedPaneID == pane.id {
                RoundedRectangle(cornerRadius: 0)
                    .stroke(BurinColors.accent.opacity(0.65), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { paneWorkspace.focusPane(pane.id) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(pane.title)
        .accessibilityAddTraits(paneWorkspace.focusedPaneID == pane.id ? .isSelected : [])
    }

    private func paneTitleBar(_ pane: AgentPaneSession) -> some View {
        HStack(spacing: 6) {
            Image(systemName: pane.isPrimary ? "sparkles" : "arrow.triangle.branch")
                .font(.burin(BurinFontSize.label, weight: .medium))
                .foregroundStyle(.secondary)
            Text(pane.title)
                .font(AgentTypography.font(11, weight: .semibold, minimum: 10))
                .lineLimit(1)
            if pane.conversation.isProcessing {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 12, height: 12)
            }
            Spacer()
            Text("#\((paneWorkspace.visiblePanes.firstIndex { $0.id == pane.id } ?? 0) + 1)")
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.secondary.opacity(0.7))
            if !pane.isPrimary {
                Button(action: { paneWorkspace.closePane(pane.id) }, label: {
                    Image(systemName: "xmark")
                        .font(.burin(BurinFontSize.label))
                        .foregroundStyle(.secondary)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .help("Close pane")
                .accessibilityLabel("Close pane")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(paneWorkspace.focusedPaneID == pane.id
                    ? BurinColors.accentWash
                    : Color.clear)
    }

    @ViewBuilder
    private func paneContent(_ pane: AgentPaneSession) -> some View {
        if pane.isPrimary {
            panelBody
        } else {
            LLMPanelView(
                conversation: pane.conversation,
                harnSidebarStore: harnSidebarStore,
                openHitlInbox: openHitlInbox,
                openWorkflowInbox: openWorkflowInbox,
                showsSideChatWorkspace: false,
                showsConversationTabs: false,
                paneID: pane.id,
                onPaneFocus: { paneWorkspace.focusPane(pane.id) },
                isFocusedPane: { paneWorkspace.focusedPaneID == pane.id }
            )
        }
    }

    func focusPane(at index: Int) {
        guard showsSideChatWorkspace,
              let pane = paneWorkspace.focusPane(at: index)
        else { return }
        conversation.windowServices?.putCaretAtEndOfMessageBox()
        NotificationCenter.default.post(
            name: .focusAIChatInput,
            object: pane.conversation,
            userInfo: [AgentPaneFocusUserInfoKey.paneID: pane.id]
        )
    }

    func focusInputIfNotificationTargetsThisPane(_ notification: Notification) {
        if let target = notification.object as? ConversationManager, target !== conversation { return }
        if let target = notification.userInfo?[AgentPaneFocusUserInfoKey.paneID] as? UUID,
           target != effectivePaneID {
            return
        }
        isInputFocused = true
        if let id = notification.userInfo?[AssistiveCommandUserInfoKey.queuedProjectPromptID] as? UUID {
            deliverReadyProjectPrompt(expectedID: id)
            return
        }
        if let inserted = notification.userInfo?[AssistiveCommandUserInfoKey.insertText] as? String,
           inputText.isEmpty || notification.userInfo?[AssistiveCommandUserInfoKey.onlyIfEmpty] as? Bool != true {
            let append = notification.userInfo?[AssistiveCommandUserInfoKey.appendText] as? Bool ?? true
            if append && !inputText.isEmpty {
                inputText += "\n\(inserted)"
            } else {
                inputText = inserted
            }
            mentionManager.checkForMention(in: inputText)
        }
        onPaneFocus()
        if notification.userInfo?[AssistiveCommandUserInfoKey.submit] as? Bool == true {
            if notification.userInfo?[AssistiveCommandUserInfoKey.submitSynchronously] as? Bool == true {
                sendMessage()
                return
            }
            DispatchQueue.main.async {
                sendMessage()
            }
        }
    }

    func deliverReadyProjectPrompt(expectedID: UUID? = nil) {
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
        dispatchOrSend(text: prompt, images: [])
    }

    func setPaneIsolationTier(_ tier: AgentPaneIsolationTier) {
        paneWorkspace.isolationTier = tier
        for pane in paneWorkspace.panes where !pane.isPrimary {
            pane.conversation.worktreePerPane = tier.usesIndependentWorkspace
            pane.conversation.worktreeInfo = tier.usesIndependentWorkspace ? nil : conversation.worktreeInfo
        }
    }

    private func workspaceUsageText(_ usage: AgentPaneUsageSummary) -> String {
        var parts = ["\(usage.paneCount) pane\(usage.paneCount == 1 ? "" : "s")"]
        if usage.runningPaneCount > 0 {
            parts.append("\(usage.runningPaneCount) running")
        }
        if usage.tokenCount > 0 {
            parts.append("\(formatTokenCount(usage.tokenCount)) tokens")
        }
        if costTracker.showCostInChat, usage.costUSD > 0 {
            parts.append(usage.costUSD < 0.01
                         ? String(format: "$%.4f", usage.costUSD)
                         : String(format: "$%.2f", usage.costUSD))
        }
        return parts.joined(separator: " / ")
    }
}
