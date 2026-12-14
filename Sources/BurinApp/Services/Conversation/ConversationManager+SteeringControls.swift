//
//  ConversationManager+SteeringControls.swift
//  burin
//

import Foundation
import BurinCore

enum PendingSteeringReminderState: String, Equatable {
    case queueing
    case pending
    case revoking
    case failed
}

struct PendingSteeringReminder: Identifiable, Equatable {
    let id: String
    var body: String
    var mode: ReminderDeliveryMode
    var source: String
    var dedupeKey: String?
    var ttlTurns: Int?
    var createdAt: Date
    var state: PendingSteeringReminderState
    var failureMessage: String?
}

extension ConversationManager {
    var pendingSteeringEntries: [ChatEntry] {
        entries.filter { entry in
            guard entry.kind == .userMessage else { return false }
            switch entry.injectState {
            case .pending, .replacing, .revoking:
                return true
            case .delivered, .failed, .revoked, .none:
                return false
            }
        }
    }

    var pendingSteeringReminders: [PendingSteeringReminder] {
        pendingReminderSteers.filter { reminder in
            reminder.state == .queueing ||
                reminder.state == .pending ||
                reminder.state == .revoking ||
                reminder.state == .failed
        }
    }

    var supportsPendingReminderRevoke: Bool {
        activeVMBridge?.sessionReminderCapability.supportsPendingRevoke == true
    }

    var hasSteeringControlSurface: Bool {
        activeVMBridge != nil ||
            !pendingSteeringEntries.isEmpty ||
            !pendingSteeringReminders.isEmpty ||
            !activeCancellableToolCalls.isEmpty
    }

    /// Offer a Quick Steer mode only when its owning bridge capability is
    /// advertised by the active Harn runtime.
    var availableQuickSteerModes: [ReminderDeliveryMode] {
        guard let bridge = activeVMBridge, bridge.isRunning else { return [] }
        let displayOrder: [ReminderDeliveryMode] = [.finishStep, .interruptImmediate, .auditOnly]
        return displayOrder.filter { mode in
            switch mode {
            case .finishStep, .interruptImmediate:
                bridge.promptDeliveryCapability.supportsSteer
            case .auditOnly:
                bridge.sessionReminderCapability.modes.contains(.auditOnly)
            }
        }
    }

    var activeCancellableToolCalls: [ToolCallEntry] {
        transcriptStore.entries.compactMap { entry in
            guard case .toolCall(let toolCall) = entry,
                  !toolCall.lifecycle.isTerminal
            else {
                return nil
            }
            return toolCall
        }
    }

    /// Send hand-typed steering as a real user turn, preserving the delivery
    /// checkpoint selected by the Quick Steer sheet.
    func sendQuickSteer(body: String, mode: ReminderDeliveryMode) {
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBody.isEmpty else { return }
        switch mode {
        case .finishStep:
            sendMidTurnSteering(trimmedBody, delivery: .afterStep)
        case .interruptImmediate:
            sendMidTurnSteering(trimmedBody, delivery: .now)
        case .auditOnly:
            let result = activeVMBridge?.recordUserAuditNote(trimmedBody) ?? .unavailable
            let noticeText: String
            switch result {
            case .recorded:
                noticeText = L10n.Steering.auditNoteSaved
            case .unsupported:
                noticeText = L10n.Steering.auditNoteUnsupported
            case .unavailable:
                noticeText = L10n.Steering.auditNoteUnavailable
            }
            var notice = ChatEntry(
                kind: .assistantText,
                text: noticeText,
                stream: .activity
            )
            notice.origin = .system
            tree.append(entry: notice, parentId: nil)
        }
    }

    func markPendingReminderDelivered(_ reminder: ReminderEntry) {
        pendingReminderSteers = pendingReminderSteers.filter { pending in
            !(
                pending.id == reminder.reminderID ||
                (pending.dedupeKey != nil && pending.dedupeKey == reminder.normalizedDedupeKey)
            )
        }
    }

    func dismissPendingSteeringReminder(id: String) {
        pendingReminderSteers = pendingReminderSteers.filter { $0.id != id }
    }

    func refreshPendingBridgeReminders() {
        guard let bridge = activeVMBridge,
              bridge.sessionReminderCapability.supportsPendingList
        else {
            return
        }

        Task { [weak self] in
            let reminders: [PendingBridgeReminder]
            do {
                reminders = try await bridge.pendingBridgeReminders()
            } catch {
                return
            }
            await MainActor.run {
                self?.mergePendingBridgeReminders(reminders)
            }
        }
    }

    func revokePendingSteeringReminder(id: String) {
        guard let reminder = pendingReminderSteers.first(where: { $0.id == id }) else {
            return
        }
        guard let bridge = activeVMBridge,
              bridge.sessionReminderCapability.supportsPendingRevoke
        else {
            dismissPendingSteeringReminder(id: id)
            return
        }
        guard reminder.state == .pending else {
            return
        }

        markPendingSteeringReminder(id: id, state: .revoking)
        Task { [weak self] in
            let result: PendingReminderMutationResult
            do {
                result = try await bridge.revokePendingReminderResult(reminderId: id)
            } catch {
                result = .unavailable
            }
            await MainActor.run {
                guard let self else { return }
                switch result {
                case .applied, .alreadyDelivered, .alreadyRevoked, .unknownReminderId:
                    self.dismissPendingSteeringReminder(id: id)
                case .unavailable:
                    self.markPendingSteeringReminder(
                        id: id,
                        state: .failed,
                        failureMessage: "Reminder revoke unavailable"
                    )
                }
            }
        }
    }

    func cancelToolCall(toolCallId: String, handleID: String? = nil) {
        let trimmed = toolCallId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let bridge = activeVMBridge else {
            appendToolCallCancellationNotice(
                toolCallId: trimmed,
                result: .unavailable
            )
            return
        }

        Task { [weak self] in
            let result: ToolCallCancellationResult
            do {
                result = try await bridge.cancelToolCallResult(toolCallId: trimmed, handleID: handleID)
            } catch {
                result = .unavailable
            }
            await MainActor.run {
                self?.appendToolCallCancellationNotice(
                    toolCallId: trimmed,
                    result: result
                )
            }
        }
    }

    private func markPendingSteeringReminder(
        id: String,
        state: PendingSteeringReminderState,
        failureMessage: String? = nil
    ) {
        guard let index = pendingReminderSteers.firstIndex(where: { $0.id == id }) else {
            return
        }
        var updated = pendingReminderSteers
        updated[index].state = state
        updated[index].failureMessage = failureMessage
        pendingReminderSteers = updated
    }

    private func replacePendingSteeringReminderID(oldID: String, newID: String) {
        guard let index = pendingReminderSteers.firstIndex(where: { $0.id == oldID }) else {
            return
        }
        var updated = pendingReminderSteers
        let existing = updated[index]
        updated[index] = PendingSteeringReminder(
            id: newID,
            body: existing.body,
            mode: existing.mode,
            source: existing.source,
            dedupeKey: existing.dedupeKey,
            ttlTurns: existing.ttlTurns,
            createdAt: existing.createdAt,
            state: existing.state,
            failureMessage: existing.failureMessage
        )
        pendingReminderSteers = updated
    }

    private func mergePendingBridgeReminders(_ reminders: [PendingBridgeReminder]) {
        var updated = pendingReminderSteers
        let remoteIDs = Set(reminders.map(\.id))
        let now = Date()

        for reminder in reminders.sorted(by: { $0.position < $1.position }) {
            if let index = pendingReminderIndex(matching: reminder, in: updated) {
                let existing = updated[index]
                updated[index] = PendingSteeringReminder(
                    id: reminder.id,
                    body: reminder.body,
                    mode: reminder.mode,
                    source: reminder.source,
                    dedupeKey: reminder.dedupeKey,
                    ttlTurns: reminder.ttlTurns,
                    createdAt: existing.createdAt,
                    state: existing.state == .revoking ? .revoking : .pending,
                    failureMessage: nil
                )
            } else {
                updated.append(PendingSteeringReminder(
                    id: reminder.id,
                    body: reminder.body,
                    mode: reminder.mode,
                    source: reminder.source,
                    dedupeKey: reminder.dedupeKey,
                    ttlTurns: reminder.ttlTurns,
                    createdAt: now,
                    state: .pending,
                    failureMessage: nil
                ))
            }
        }

        updated.removeAll { reminder in
            guard reminder.source == "bridge",
                  !remoteIDs.contains(reminder.id)
            else {
                return false
            }
            return reminder.state == .pending
        }
        pendingReminderSteers = updated
    }

    private func pendingReminderIndex(
        matching reminder: PendingBridgeReminder,
        in pending: [PendingSteeringReminder]
    ) -> Int? {
        if let index = pending.firstIndex(where: { $0.id == reminder.id }) {
            return index
        }
        guard let dedupeKey = reminder.dedupeKey?.trimmingCharacters(in: .whitespacesAndNewlines),
              !dedupeKey.isEmpty
        else {
            return nil
        }
        return pending.firstIndex { $0.dedupeKey == dedupeKey }
    }

    private func appendSteeringNotice(_ message: String) {
        var entry = ChatEntry(kind: .assistantText, text: message, stream: .activity)
        entry.origin = .system
        tree.append(entry: entry, parentId: nil)
        appendConversationLogEntry(entry)
    }

    private func appendToolCallCancellationNotice(
        toolCallId: String,
        result: ToolCallCancellationResult
    ) {
        let message: String
        switch result {
        case .cancelled:
            message = "Cancel request for tool call \(shortToolCallId(toolCallId)) was accepted."
        case .alreadyCancelled:
            message = "Tool call \(shortToolCallId(toolCallId)) was already being cancelled."
        case .notFound:
            message = "Tool call \(shortToolCallId(toolCallId)) was no longer active."
        case .unavailable:
            message = "Cancel request for tool call \(shortToolCallId(toolCallId)) could not be sent."
        case .unknown(let status):
            message = "Cancel request for tool call \(shortToolCallId(toolCallId)) returned \(status)."
        }
        var entry = ChatEntry(kind: .assistantText, text: message, stream: .activity)
        entry.origin = .system
        tree.append(entry: entry, parentId: nil)
        appendConversationLogEntry(entry)
    }

    private func shortToolCallId(_ id: String) -> String {
        String(id.prefix(12))
    }
}
