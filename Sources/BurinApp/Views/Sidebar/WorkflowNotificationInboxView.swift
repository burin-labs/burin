//
//  WorkflowNotificationInboxView.swift
//  burin
//
//  Sidebar inbox for blocked, resumable, and missed workflow sessions.
//

import SwiftUI

struct WorkflowNotificationInboxView: View {
    let notifications: [WorkflowNotificationPayload]
    let onReplay: (WorkflowNotificationPayload) -> Void
    let onDrop: (WorkflowNotificationPayload) -> Void
    let onDismiss: (WorkflowNotificationPayload) -> Void

    var body: some View {
        Group {
            if notifications.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "tray")
                        .font(.system(size: 24))
                        .foregroundColor(.secondary.opacity(0.5))
                    Text("No workflow notifications")
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                    Text("Agent questions, approvals, and finished, failed, or missed workflow sessions will appear here.")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 300)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(BurinSpacing.lg)
            } else {
                ScrollView {
                    LazyVStack(spacing: BurinSpacing.md) {
                        ForEach(notifications) { notification in
                            WorkflowNotificationRow(
                                notification: notification,
                                onReplay: { onReplay(notification) },
                                onDrop: { onDrop(notification) },
                                onDismiss: { onDismiss(notification) }
                            )
                        }
                    }
                    .padding(BurinSpacing.md)
                }
            }
        }
    }
}

private struct WorkflowNotificationRow: View {
    let notification: WorkflowNotificationPayload
    let onReplay: () -> Void
    let onDrop: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            HStack(alignment: .top, spacing: BurinSpacing.sm) {
                Image(systemName: iconName)
                    .font(.burin(BurinFontSize.bodyLarge))
                    .foregroundColor(tint)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 3) {
                    Text(notification.title)
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    FlowLayout(spacing: BurinSpacing.sm) {
                        Text(notification.kind.label)
                        if let occurredAt = notification.occurredAt {
                            Text(occurredAt.formatted(date: .abbreviated, time: .shortened))
                        }
                    }
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                }
            }

            if let detail = notification.detail {
                Text(detail)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            metadata
            if let rawResult = notification.rawResult {
                DisclosureGroup("Details") {
                    Text(rawResult)
                        .font(.burin(BurinFontSize.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.secondary)
            }
            actions
        }
        .padding(BurinSpacing.md)
        .background(BurinColors.sectionBackground)
        .continuousCornerRadius(BurinCornerRadius.lg)
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.lg, style: .continuous)
                .stroke(BurinColors.borderSubtle.opacity(0.7), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var metadata: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let requiredAction = notification.requiredAction {
                Text(requiredAction)
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .foregroundColor(tint)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let eventID = notification.eventID {
                Text("Event \(eventID)")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
            }
            if let transcriptID = notification.transcriptID {
                Text("Transcript \(transcriptID)")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
            }
            if let resourceURL = notification.resourceURL {
                Text(resourceURL)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.accent)
                    .textSelection(.enabled)
            }
        }
    }

    private var actions: some View {
        HStack(spacing: BurinSpacing.sm) {
            if notification.allowsReplay {
                Button("Replay", action: onReplay)
                    .buttonStyle(.burinPrimary)
                    .controlSize(.small)
            }
            if notification.allowsDrop {
                Button("Drop", role: .destructive, action: onDrop)
                    .buttonStyle(.burinDestructive)
                    .controlSize(.small)
            }
            Spacer()
            Button("Dismiss", action: onDismiss)
                .buttonStyle(.burinStandard)
                .controlSize(.small)
        }
    }

    private var iconName: String {
        switch notification.kind {
        case .completed:
            return "checkmark.circle.fill"
        case .failed:
            return "xmark.circle.fill"
        case .authNeeded:
            return "key.horizontal"
        case .approvalNeeded:
            return "checkmark.shield"
        case .handoff:
            return "arrow.triangle.branch"
        case .dlq:
            return "exclamationmark.triangle.fill"
        case .catchup:
            return "clock.badge.exclamationmark"
        case .resumed:
            return "arrow.uturn.right.circle.fill"
        }
    }

    private var tint: Color {
        switch notification.kind {
        case .completed, .resumed:
            return .green
        case .failed, .dlq:
            return .red
        case .authNeeded, .approvalNeeded, .handoff, .catchup:
            return .orange
        }
    }
}
