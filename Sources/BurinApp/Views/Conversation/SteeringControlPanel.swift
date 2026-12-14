//
//  SteeringControlPanel.swift
//  burin
//

import BurinCore
import SwiftUI

struct SteeringControlPanel: View {
    @ObservedObject var conversation: ConversationManager
    let onQuickSteer: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // A control, not a section header. For most of a run this row is the
            // only thing in the panel, and a bare "Steering" caption over
            // nothing reads as a state that arrived unannounced rather than
            // something you can press.
            HStack(spacing: 5) {
                Button(action: onQuickSteer, label: {
                    HStack(spacing: 5) {
                        Image(systemName: "plus.message")
                            .font(AgentTypography.font(10, minimum: 9))
                        Text(L10n.Steering.steerAgent)
                            .font(AgentTypography.font(10, weight: .semibold, minimum: 9))
                    }
                    .foregroundColor(.secondary)
                    .contentShape(Rectangle())
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(L10n.Steering.steerAgentHelp)
                .accessibilityLabel(L10n.Steering.steerAgent)
                Spacer()
            }

            if !conversation.pendingSteeringEntries.isEmpty {
                sectionHeader(title: L10n.Steering.waitingToSend, systemImage: "text.bubble")
                ForEach(conversation.pendingSteeringEntries) { entry in
                    pendingSteerRow(entry)
                }
            }
            if !conversation.pendingSteeringReminders.isEmpty {
                sectionHeader(title: L10n.Steering.pendingReminders, systemImage: "bell.badge")
                ForEach(conversation.pendingSteeringReminders) { reminder in
                    pendingReminderRow(reminder)
                }
            }
            if !conversation.activeCancellableToolCalls.isEmpty {
                sectionHeader(title: L10n.Steering.activeTools, systemImage: "wrench.and.screwdriver")
                ForEach(conversation.activeCancellableToolCalls) { call in
                    activeToolCallRow(call)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.55))
        .onAppear {
            conversation.refreshPendingBridgeReminders()
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if Task.isCancelled { break }
                await MainActor.run {
                    conversation.refreshPendingBridgeReminders()
                }
            }
        }
    }

    private func sectionHeader(title: String, systemImage: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(AgentTypography.font(10, minimum: 9))
                .foregroundColor(.secondary)
            Text(title)
                .font(AgentTypography.font(10, weight: .semibold, minimum: 9))
                .foregroundColor(.secondary)
            Spacer()
        }
    }

    private func pendingSteerRow(_ entry: ChatEntry) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(compactSteeringText(entry.text))
                    .font(AgentTypography.font(11, minimum: 10))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Text("user, steer, \(formatSteeringTimestamp(entry.timestamp))")
                    .font(AgentTypography.font(9, minimum: 8))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Text(steeringStateLabel(entry.injectState))
                .font(AgentTypography.font(9, weight: .medium, minimum: 8))
                .foregroundColor(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.secondary.opacity(0.08))
                .continuousCornerRadius(3)
            Spacer()
            Button(action: {
                conversation.withdrawPendingUserMessage(entryId: entry.id)
            }, label: {
                Image(systemName: "xmark.circle")
                    .font(AgentTypography.font(12, minimum: 11))
                    .foregroundColor(.red.opacity(0.85))
                    .frame(width: 18, height: 18)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .disabled(entry.injectState != .pending || entry.injectMessageId == nil)
            .help("Revoke pending steer")
            .accessibilityLabel("Revoke pending steer")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.55))
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func pendingReminderRow(_ reminder: PendingSteeringReminder) -> some View {
        let canRevoke = conversation.supportsPendingReminderRevoke
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(compactSteeringText(reminder.body))
                    .font(AgentTypography.font(11, minimum: 10))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Text(pendingReminderMetadata(reminder))
                    .font(AgentTypography.font(9, minimum: 8))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Text(reminder.state.rawValue)
                .font(AgentTypography.font(9, weight: .medium, minimum: 8))
                .foregroundColor(reminder.state == .failed ? .red.opacity(0.85) : .secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.secondary.opacity(0.08))
                .continuousCornerRadius(3)
            Spacer()
            Button(action: {
                if canRevoke {
                    conversation.revokePendingSteeringReminder(id: reminder.id)
                } else {
                    conversation.dismissPendingSteeringReminder(id: reminder.id)
                }
            }, label: {
                Image(systemName: canRevoke ? "bell.slash" : "xmark.circle")
                    .font(AgentTypography.font(12, minimum: 11))
                    .foregroundColor(canRevoke ? .red.opacity(0.85) : .secondary)
                    .frame(width: 18, height: 18)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .disabled(canRevoke && reminder.state != .pending)
            .help(canRevoke ? "Revoke reminder" : "Hide reminder")
            .accessibilityLabel(canRevoke ? "Revoke reminder" : "Hide reminder")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.55))
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func activeToolCallRow(_ call: ToolCallEntry) -> some View {
        HStack(spacing: 8) {
            Image(systemName: ToolPresentationRegistry.presentation(for: call.name, kind: call.kind).symbolName)
                .font(AgentTypography.font(11, minimum: 10))
                .foregroundColor(.secondary)
            Text(toolCallLabel(call))
                .font(AgentTypography.font(11, weight: .medium, minimum: 10))
                .foregroundColor(.primary)
                .lineLimit(1)
            Text(toolCallLifecycleLabel(call.lifecycle))
                .font(AgentTypography.font(9, weight: .medium, minimum: 8))
                .foregroundColor(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.secondary.opacity(0.08))
                .continuousCornerRadius(3)
            Spacer()
            Button(action: {
                conversation.cancelToolCall(toolCallId: call.id)
            }, label: {
                Image(systemName: "stop.circle")
                    .font(AgentTypography.font(12, minimum: 11))
                    .foregroundColor(.red.opacity(0.85))
                    .frame(width: 18, height: 18)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .help("Cancel tool call")
            .accessibilityLabel("Cancel tool call")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.55))
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func compactSteeringText(_ text: String) -> String {
        let collapsed = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > 90 else { return collapsed }
        return "\(collapsed.prefix(87))..."
    }

    private func steeringStateLabel(_ state: ChatEntryInjectState?) -> String {
        switch state {
        case .pending: return "pending"
        case .replacing: return "replacing"
        case .revoking: return "revoking"
        case .delivered: return "delivered"
        case .failed: return "failed"
        case .revoked: return "revoked"
        case .none: return "unknown"
        }
    }

    /// The row under a queued note. It says when the agent will see it and how
    /// long it will wait — not the wire slots that encode those (`audit_only`,
    /// the dedupe key, `ttl`), which belong to `ReminderSpec`.
    private func pendingReminderMetadata(_ reminder: PendingSteeringReminder) -> String {
        var parts = [reminder.mode.presentation.label]
        if let ttlTurns = reminder.ttlTurns {
            parts.append(L10n.Steering.expiresAfterTurns(ttlTurns))
        }
        parts.append(formatSteeringTimestamp(reminder.createdAt))
        return parts.metadataJoined()
    }

    private func formatSteeringTimestamp(_ date: Date) -> String {
        date.formatted(.dateTime.hour().minute().second())
    }

    private func toolCallLabel(_ call: ToolCallEntry) -> String {
        call.title ?? ToolPresentationRegistry.presentation(for: call.name, kind: call.kind).label
    }

    private func toolCallLifecycleLabel(_ lifecycle: ToolCallLifecycle) -> String {
        switch lifecycle {
        case .parsing: return "parsing"
        case .pendingExecution: return "pending"
        case .executing: return "running"
        case .completed: return "complete"
        case .failed: return "failed"
        case .stopped: return "stopped"
        case .parseAborted: return "aborted"
        }
    }
}
