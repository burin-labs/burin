//
//  PlannerChatViews.swift
//  burin
//

import SwiftUI
import BurinCore

struct PlannerQuestionBubbleView: View {
    let entry: ChatEntry
    let isPending: Bool
    let onSubmit: (String) -> Void
    let onSkip: () -> Void

    @State private var answer = ""
    @State private var selected = Set<Int>()

    private var request: AgentQuestionRequest? {
        entry.toolInputJson?.data(using: .utf8).flatMap { try? JSONDecoder().decode(AgentQuestionRequest.self, from: $0) }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ChatAvatar(systemName: "questionmark.bubble.fill", tint: BurinColors.accent)

            VStack(alignment: .leading, spacing: 10) {
                // The question itself, then its explanation.
                let paragraphs = entry.text.split(separator: "\n\n", maxSplits: 1)
                ForEach(Array(paragraphs.enumerated()), id: \.offset) { index, paragraph in
                    Text(paragraph)
                        .font(AgentTypography.font(12, weight: index == 0 ? .semibold : .regular, minimum: 11))
                        .foregroundColor(.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if isPending {
                    if let request, !request.options.isEmpty {
                        if request.multiple {
                            ForEach(Array(request.options.enumerated()), id: \.offset) { index, option in
                                Toggle(option, isOn: Binding(get: { selected.contains(index) }, set: { enabled in
                                    if enabled { selected.insert(index) } else { selected.remove(index) }
                                }))
                            }
                            Button("Answer with selected choices") { onSubmit(selected.sorted().map { request.options[$0] }.joined(separator: "; ")) }
                                .buttonStyle(.burinStandard)
                                .disabled(selected.isEmpty)
                        } else {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 8) { optionButtons(request.options) }
                                VStack(alignment: .leading, spacing: 8) { optionButtons(request.options) }
                            }
                        }
                    }
                    if request?.yesOptions.isEmpty ?? true {
                        HStack(spacing: 8) {
                            TextField("Answer", text: $answer)
                                .textFieldStyle(.burin)
                                .font(AgentTypography.font(12, minimum: 11))
                                .onSubmit { submitIfPossible() }

                            Button("Submit") {
                                submitIfPossible()
                            }
                            .buttonStyle(.burinPrimary)
                            .keyboardShortcut(.return, modifiers: .command)
                            .disabled(answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                            Button("Skip") {
                                onSkip()
                            }
                            .buttonStyle(.plain)
                            .foregroundColor(.secondary)
                        }
                    }
                } else {
                    // Nothing is stored when the person stopped instead.
                    let answer = entry.toolResult ?? L10n.Chat.noAnswer
                    HStack(spacing: 6) {
                        if request?.yesOptions.contains(answer) == true {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.green)
                        }
                        Text(answer)
                            .font(AgentTypography.font(11, minimum: 10))
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(BurinColors.surfaceTint)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(BurinColors.accent.opacity(0.18), lineWidth: 1)
            }
        }
        .padding(.horizontal, 6)
    }

    private func optionButtons(_ options: [String]) -> some View {
        ForEach(Array(options.enumerated()), id: \.offset) { _, option in
            Button(option) { onSubmit(option) }
                .buttonStyle(.burinStandard)
        }
    }

    private func submitIfPossible() {
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onSubmit(trimmed)
    }
}

struct PlannerPlanCardView: View {
    let entry: ChatEntry
    let projectRoot: String
    let onApprove: () -> Void
    let onAskChanges: (String) -> Void
    let onDiscard: () -> Void

    @State private var changeRequest = ""
    @State private var isRequestingChanges = false

    private var plan: PlannerPlan? {
        PlannerPlanParser.parse(entry.text)
    }

    private var status: String? {
        entry.toolResult
    }

    private var actionsEnabled: Bool {
        status == nil || status?.isEmpty == true
    }

    var body: some View {
        if let plan, status == "approved" {
            approvedSummary(plan)
        } else if let plan {
            HStack(alignment: .top, spacing: 10) {
                ChatAvatar(systemName: "map.fill", tint: .cyan)

                VStack(alignment: .leading, spacing: 12) {
                    header(plan)
                    targets(plan.targets)
                    numberedList(title: String(localized: "Tasks"), items: plan.tasks)
                    disclosure(title: String(localized: "Why these files"), items: plan.grounding.map(\.displayText))
                    disclosure(title: String(localized: "How to verify"), items: plan.verification)
                    actionBar
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.65))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.cyan.opacity(0.22), lineWidth: 1)
                }
            }
            .padding(.horizontal, 6)
        } else {
            AssistantTextView(text: entry.text, isStreaming: false, isPlanPhase: true, entryId: entry.id, projectRoot: projectRoot)
        }
    }

    /// Once approved, the plan collapses to one line; the steps stay one click away.
    private func approvedSummary(_ plan: PlannerPlan) -> some View {
        let count = plan.tasks.count
        let title = count == 0
            ? "Plan approved"
            : "Plan approved, \(count) \(count == 1 ? "step" : "steps")"
        return DisclosureGroup {
            numberedList(title: String(localized: "Steps"), items: plan.tasks)
                .padding(.top, 4)
        } label: {
            Label(title, systemImage: "checkmark.circle.fill")
                .font(AgentTypography.font(11, weight: .medium, minimum: 10))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func header(_ plan: PlannerPlan) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(plan.direction)
                    .font(AgentTypography.font(13, weight: .semibold, minimum: 12))
                    .foregroundColor(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if plan.ready {
                    Label("Ready", systemImage: "checkmark.seal.fill")
                        .font(AgentTypography.font(10, weight: .medium, minimum: 9))
                        .foregroundColor(.green)
                }
            }
            if let modeLabel = plan.modeLabel {
                Text(modeLabel)
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder
    private func targets(_ targets: [String]) -> some View {
        if !targets.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Targets")
                    .font(AgentTypography.font(11, weight: .semibold, minimum: 10))
                    .foregroundColor(.secondary)
                ForEach(targets, id: \.self) { path in
                    Button(action: { openPath(path) }, label: {
                        HStack(spacing: 6) {
                            Image(systemName: "doc.text")
                                .foregroundColor(BurinColors.accent.opacity(0.8))
                            Text(path)
                                .font(.system(size: 11, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .foregroundColor(BurinColors.accent.opacity(0.85))
                    })
                    .buttonStyle(.plain)
                    .help(path)
                }
            }
        }
    }

    @ViewBuilder
    private func numberedList(title: String, items: [String]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(AgentTypography.font(11, weight: .semibold, minimum: 10))
                    .foregroundColor(.secondary)
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    HStack(alignment: .top, spacing: 8) {
                        Text("\(index + 1).")
                            .font(AgentTypography.font(11, weight: .semibold, minimum: 10))
                            .foregroundColor(.secondary)
                            .frame(width: 18, alignment: .trailing)
                        Text(item)
                            .font(AgentTypography.font(11, minimum: 10))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func disclosure(title: String, items: [String]) -> some View {
        if !items.isEmpty {
            DisclosureGroup(title) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                        Text(item)
                            .font(AgentTypography.font(11, minimum: 10))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, 4)
            }
            .font(AgentTypography.font(11, weight: .semibold, minimum: 10))
        }
    }

    @ViewBuilder
    private var actionBar: some View {
        if let status, !status.isEmpty {
            Label(statusLabel(status), systemImage: statusIcon(status))
                .font(AgentTypography.font(11, weight: .medium, minimum: 10))
                .foregroundColor(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if isRequestingChanges {
                    TextField("What should change?", text: $changeRequest, axis: .vertical)
                        .textFieldStyle(.burin)
                        .lineLimit(1...3)
                }
                // The three actions never truncate: they sit on one row when the
                // panel is wide enough, otherwise the primary action takes its own
                // row, otherwise they stack.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        approveButton
                        askChangesButton
                        discardButton
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        approveButton
                        HStack(spacing: 8) {
                            askChangesButton
                            discardButton
                        }
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        approveButton
                        askChangesButton
                        discardButton
                    }
                }
            }
        }
    }

    private var approveButton: some View {
        Button(action: onApprove) {
            planActionLabel("Approve & execute", systemImage: "play.fill")
        }
        .buttonStyle(.burinPrimary)
        .controlSize(.small)
        .disabled(!actionsEnabled)
    }

    private var askChangesButton: some View {
        Button(action: requestChanges) {
            planActionLabel(isRequestingChanges ? "Send changes" : "Ask for changes", systemImage: "arrow.triangle.2.circlepath")
        }
        .buttonStyle(.burinStandard)
        .controlSize(.small)
        .disabled(!actionsEnabled)
    }

    private var discardButton: some View {
        Button(role: .destructive, action: onDiscard) {
            planActionLabel("Discard", systemImage: "xmark")
        }
        .buttonStyle(.burinDestructive)
        .controlSize(.small)
        .disabled(!actionsEnabled)
    }

    /// An action label keeps its full text: it wraps before it would ellipsize.
    private func planActionLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .fixedSize(horizontal: true, vertical: true)
    }

    private func requestChanges() {
        if isRequestingChanges {
            onAskChanges(changeRequest)
        } else {
            isRequestingChanges = true
        }
    }

    private func openPath(_ path: String) {
        let resolved = path.hasPrefix("/") || projectRoot.isEmpty
            ? path
            : (projectRoot as NSString).appendingPathComponent(path)
        NotificationCenter.default.post(
            name: .openFileInEditor,
            object: nil,
            userInfo: ["filePath": resolved, Notification.isFromPerson: true]
        )
    }

    private func statusLabel(_ status: String) -> String {
        switch status {
        case "approved": return String(localized: "Approved for execution")
        case "discarded": return String(localized: "Discarded")
        case "changes_requested": return String(localized: "Changes requested")
        default: return status
        }
    }

    private func statusIcon(_ status: String) -> String {
        switch status {
        case "approved": return "checkmark.circle.fill"
        case "discarded": return "xmark.circle.fill"
        case "changes_requested": return "arrow.triangle.2.circlepath"
        default: return "info.circle"
        }
    }
}
