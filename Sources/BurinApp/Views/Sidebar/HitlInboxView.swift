//
//  HitlInboxView.swift
//  burin
//
//  Shared HITL inbox list used by the sidebar and status-bar affordance.
//

import SwiftUI

struct HitlInboxView: View {
    let requests: [HitlRequestSummary]
    let respondingIDs: Set<String>
    let onSubmit: (HitlRequestSummary, HitlResponseAction) -> Void
    let showsEmptyState: Bool
    let wrapsListInScroll: Bool

    init(
        requests: [HitlRequestSummary],
        respondingIDs: Set<String>,
        showsEmptyState: Bool = true,
        wrapsListInScroll: Bool = true,
        onSubmit: @escaping (HitlRequestSummary, HitlResponseAction) -> Void
    ) {
        self.requests = requests
        self.respondingIDs = respondingIDs
        self.showsEmptyState = showsEmptyState
        self.wrapsListInScroll = wrapsListInScroll
        self.onSubmit = onSubmit
    }

    var body: some View {
        Group {
            if requests.isEmpty {
                if showsEmptyState {
                    emptyState
                }
            } else if wrapsListInScroll {
                ScrollView {
                    requestList
                    .padding(BurinSpacing.md)
                }
            } else {
                requestList
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "person.badge.key")
                .font(.system(size: 24))
                .foregroundColor(.secondary.opacity(0.5))
            Text("No pending requests")
                .font(.burin(BurinFontSize.body, weight: .semibold))
            Text("""
            Agent questions, approvals, and escalations will appear here \
            when a Harn session needs your input.
            """)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(BurinSpacing.lg)
    }

    private var requestList: some View {
        LazyVStack(spacing: BurinSpacing.md) {
            ForEach(requests) { request in
                HitlRequestRowView(
                    request: request,
                    isResponding: respondingIDs.contains(request.id),
                    onSubmit: { action in
                        onSubmit(request, action)
                    }
                )
            }
        }
    }
}

private struct HitlRequestRowView: View {
    let request: HitlRequestSummary
    let isResponding: Bool
    let onSubmit: (HitlResponseAction) -> Void

    @State private var answerText = ""
    @AppStorage(BurinAccessibilityDefaultsKey.singleHandInput) private var singleHandInput = false

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            header
            bodyText
            supplementalText
            controls
        }
        .padding(BurinSpacing.md)
        .background(BurinColors.sectionBackground)
        .continuousCornerRadius(BurinCornerRadius.lg)
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.lg, style: .continuous)
                .stroke(BurinColors.borderSubtle.opacity(0.7), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("hitl.request.\(request.kind.rawValue)")
        .accessibilityLabel("\(request.kindTitle): \(request.title)")
    }

    private var header: some View {
        HStack(alignment: .top, spacing: BurinSpacing.sm) {
            Image(systemName: request.kind.iconName)
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(BurinColors.accent)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(request.kindTitle)
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                Text(request.agentLabel)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }

            Spacer()

            Text(request.requestedAtText)
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.secondary)
        }
    }

    private var bodyText: some View {
        Text(request.title)
            .font(.burin(BurinFontSize.body))
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var supplementalText: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let context = request.context {
                Text(context)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !request.reviewers.isEmpty {
                Text("Requested reviewers: \(request.reviewers.joined(separator: ", "))")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }

            if request.requiresSecondApprover {
                Text("Requires second approver")
                    .font(.burin(BurinFontSize.caption, weight: .semibold))
                    .foregroundColor(BurinColors.accent)
                    .padding(.horizontal, BurinSpacing.sm)
                    .padding(.vertical, 4)
                    .background(BurinColors.accentWash)
                    .continuousCornerRadius(BurinCornerRadius.md)
            }

            if !request.approversOnRecord.isEmpty {
                Text("Approvers on record: \(request.approversOnRecord.joined(separator: ", "))")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }

            if request.kind == .escalation, let escalationRole = request.escalationRole {
                Text("Escalation target: \(escalationRole)")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder
    private var controls: some View {
        switch request.controlDescriptor {
        case .answer(let prompt, let submitTitle):
            HStack(spacing: BurinSpacing.sm) {
                TextField(prompt, text: $answerText)
                    .textFieldStyle(.burin)
                    .disabled(isResponding)
                    .accessibilityLabel(prompt)

                actionButton(submitTitle, isPrimary: true) {
                    let trimmed = answerText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    onSubmit(.answer(trimmed))
                    answerText = ""
                }
                .disabled(isResponding || answerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        case .buttons(let actions):
            actionButtons(actions)
        }
    }

    private func actionButtons(_ actions: [HitlActionDescriptor]) -> some View {
        HStack(spacing: BurinSpacing.sm) {
            ForEach(actions, id: \.title) { descriptor in
                actionButton(descriptor.title, isPrimary: descriptor.isPrimary) {
                    onSubmit(descriptor.action)
                }
                .disabled(isResponding)
            }

            if isResponding {
                ProgressView()
                    .controlSize(.small)
            }
        }
    }

    private func actionButton(
        _ title: String,
        isPrimary: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.burin(BurinFontSize.body, weight: .medium))
                .foregroundColor(isPrimary ? .white : .primary)
                .padding(.horizontal, BurinSpacing.md)
                .padding(.vertical, BurinSpacing.sm)
                .frame(minWidth: 88)
                .frame(minHeight: singleHandInput ? AccessibilityPreferences.minimumHitTarget() : 0)
                .background(isPrimary ? BurinColors.accent : BurinColors.surfaceSubtle)
                .overlay(
                    RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                        .stroke(
                            isPrimary ? BurinColors.accent.opacity(0.35) : BurinColors.borderSubtle.opacity(0.7),
                            lineWidth: 1
                        )
                )
                .continuousCornerRadius(BurinCornerRadius.md)
        }
        .buttonStyle(.plain)
        .plainButtonHover()
        .accessibilityLabel(title)
    }
}

#Preview("Requests Inbox") {
    HitlInboxView(
        requests: [
            HitlRequestSummary(
                id: "hitl_question_preview",
                requestID: "hitl_question_preview",
                traceID: "trace-question",
                kind: .question,
                agentLabel: "BURIN Agent",
                title: "Rename this PR?",
                context: "Default: no",
                requestedAt: Date(),
                reviewers: [],
                approversOnRecord: [],
                approvalQuorum: nil,
                dualControlThreshold: nil,
                dualControlTotalApprovers: nil,
                escalationRole: nil,
                rawPayload: "{}"
            ),
            HitlRequestSummary(
                id: "hitl_approval_preview",
                requestID: "hitl_approval_preview",
                traceID: "trace-approval",
                kind: .approval,
                agentLabel: "BURIN Agent",
                title: "Push release branch",
                context: "Production deploy to main branch",
                requestedAt: Date().addingTimeInterval(-60),
                reviewers: ["riley"],
                approversOnRecord: [],
                approvalQuorum: 1,
                dualControlThreshold: nil,
                dualControlTotalApprovers: nil,
                escalationRole: nil,
                rawPayload: "{}"
            ),
            HitlRequestSummary(
                id: "hitl_dual_preview",
                requestID: "hitl_dual_preview",
                traceID: "trace-dual",
                kind: .dualControl,
                agentLabel: "BURIN Agent",
                title: "Rotate production credentials",
                context: "2-of-3 approval required",
                requestedAt: Date().addingTimeInterval(-120),
                reviewers: ["alex", "casey", "sam"],
                approversOnRecord: ["alex"],
                approvalQuorum: nil,
                dualControlThreshold: 2,
                dualControlTotalApprovers: 3,
                escalationRole: nil,
                rawPayload: "{}"
            ),
            HitlRequestSummary(
                id: "hitl_escalation_preview",
                requestID: "hitl_escalation_preview",
                traceID: "trace-escalation",
                kind: .escalation,
                agentLabel: "BURIN Agent",
                title: "Need an operator override for this deploy.",
                context: "Escalate to admin",
                requestedAt: Date().addingTimeInterval(-240),
                reviewers: [],
                approversOnRecord: [],
                approvalQuorum: nil,
                dualControlThreshold: nil,
                dualControlTotalApprovers: nil,
                escalationRole: "admin",
                rawPayload: "{}"
            )
        ],
        respondingIDs: [],
        onSubmit: { _, _ in }
    )
    .frame(width: 420, height: 520)
    .padding()
}
