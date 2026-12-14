//
//  HarnVMBridge+PendingReminders.swift
//  BurinCore
//

import Foundation

public enum PendingReminderMutationResult: Sendable, Equatable {
    case applied
    case alreadyDelivered
    case alreadyRevoked
    case unknownReminderId
    case unavailable
}

public enum UserAuditNoteResult: Sendable, Equatable {
    case recorded
    case unsupported
    case unavailable
}

public struct PendingBridgeReminder: Identifiable, Sendable, Equatable {
    public let id: String
    public let body: String
    public let mode: ReminderDeliveryMode
    public let source: String
    public let dedupeKey: String?
    public let ttlTurns: Int?
    public let position: Int

    public init(
        id: String,
        body: String,
        mode: ReminderDeliveryMode,
        source: String,
        dedupeKey: String?,
        ttlTurns: Int?,
        position: Int
    ) {
        self.id = id
        self.body = body
        self.mode = mode
        self.source = source
        self.dedupeKey = dedupeKey
        self.ttlTurns = ttlTurns
        self.position = position
    }
}

extension HarnVMBridge {
    static func isHostOriginatedReminder(_ spec: ReminderSpec) -> Bool {
        spec.contentOrigin == .host
    }

    func validateReminderOrigin(_ spec: ReminderSpec) -> Bool {
        let isHostOriginated = Self.isHostOriginatedReminder(spec)
        assert(
            isHostOriginated,
            "sendReminder received user-authored content; route user input through deliverUserMessage instead."
        )
        return isHostOriginated
    }

    /// Inject host-originated ambient context without pretending it is a user turn.
    @discardableResult
    public func sendReminder(
        spec: ReminderSpec,
        mode: ReminderDeliveryMode = .finishStep
    ) -> Bool {
        guard validateReminderOrigin(spec) else { return false }
        guard isRunning, let sessionId else { return false }
        guard let params = reminderParams(spec: spec, mode: mode, sessionId: sessionId) else {
            return false
        }
        sendNotification(method: ACPAgentMethod.sessionRemind.rawValue, params: params)
        return true
    }

    /// Save a person's note in the session's audit trail. The model never
    /// reads an audit-only reminder, which is why user text may cross the
    /// reminder boundary here and nowhere else.
    @discardableResult
    public func recordUserAuditNote(_ text: String) -> UserAuditNoteResult {
        guard isRunning, let sessionId else { return .unavailable }
        guard sessionReminderCapability.modes.contains(.auditOnly) else { return .unsupported }
        guard let params = reminderParams(
                  spec: ReminderSpec(contentOrigin: .user, body: text, tags: ["user_note"]),
                  mode: .auditOnly,
                  sessionId: sessionId
              ) else { return .unavailable }
        sendNotification(method: ACPAgentMethod.sessionRemind.rawValue, params: params)
        return .recorded
    }

    /// Queue a host reminder through request/response and return its accepted id.
    public func sendReminderRequest(
        spec: ReminderSpec,
        mode: ReminderDeliveryMode = .finishStep
    ) async throws -> String? {
        guard validateReminderOrigin(spec) else { return nil }
        guard isRunning, let sessionId else { return nil }
        guard let params = reminderParams(spec: spec, mode: mode, sessionId: sessionId) else {
            return nil
        }
        let response = try await sendRequest(method: ACPAgentMethod.sessionRemind.rawValue, params: params)
        guard case .object(let fields) = response else {
            return spec.id
        }
        if case .string(let id)? = fields["reminderId"] {
            return id
        }
        if case .string(let id)? = fields["reminder_id"] {
            return id
        }
        return spec.id
    }

    private func reminderParams(
        spec: ReminderSpec,
        mode: ReminderDeliveryMode,
        sessionId: String
    ) -> ACPValue? {
        guard case .object(var fields) = ACPValue(jsonEncodable: spec) else {
            return nil
        }
        fields["sessionId"] = .string(sessionId)
        fields["mode"] = .string(mode.rawValue)
        return .object(fields)
    }

    public func pendingBridgeReminders() async throws -> [PendingBridgeReminder] {
        guard isRunning, let sessionId else { return [] }
        guard sessionReminderCapability.supportsPendingList else { return [] }
        let response = try await sendRequest(
            method: ACPAgentMethod.sessionPendingPrompts.rawValue,
            params: .object(["sessionId": .string(sessionId)])
        )
        guard case .object(let fields) = response,
              case .array(let reminders)? = fields["reminders"] else {
            return []
        }
        return reminders.compactMap(Self.pendingBridgeReminder(from:))
    }

    @discardableResult
    public func revokePendingReminder(reminderId: String) async throws -> Bool {
        let result = try await revokePendingReminderResult(reminderId: reminderId)
        return result == .applied || result == .alreadyRevoked
    }

    @discardableResult
    public func revokePendingReminderResult(reminderId: String) async throws -> PendingReminderMutationResult {
        guard isRunning, let sessionId else { return .unavailable }
        guard sessionReminderCapability.supportsPendingRevoke else { return .unavailable }
        do {
            let response = try await sendRequest(
                method: ACPAgentMethod.sessionRevokeReminder.rawValue,
                params: .object([
                    "sessionId": .string(sessionId),
                    "reminderId": .string(reminderId)
                ])
            )
            if case .object(let fields) = response,
               let status = fields["status"]?.stringValue {
                return Self.pendingReminderResult(status: status)
            }
            return .applied
        } catch let error as HarnVMError {
            if let result = Self.pendingReminderSadPathResult(error) {
                return result
            }
            throw error
        }
    }

    private static func pendingBridgeReminder(from value: ACPValue) -> PendingBridgeReminder? {
        guard case .object(let fields) = value,
              fields["kind"]?.stringValue == "reminder",
              let reminderId = fields["reminderId"]?.stringValue ?? fields["id"]?.stringValue,
              let body = fields["body"]?.stringValue,
              let modeRaw = fields["mode"]?.stringValue,
              let mode = ReminderDeliveryMode(rawValue: modeRaw) else {
            return nil
        }
        return PendingBridgeReminder(
            id: reminderId,
            body: body,
            mode: mode,
            source: fields["source"]?.stringValue ?? "bridge",
            dedupeKey: fields["dedupeKey"]?.stringValue ?? fields["dedupe_key"]?.stringValue,
            ttlTurns: fields["ttlTurns"]?.intValue ?? fields["ttl_turns"]?.intValue,
            position: fields["position"]?.intValue ?? 0
        )
    }

    private static func pendingReminderResult(status: String) -> PendingReminderMutationResult {
        switch status {
        case "revoked":
            return .applied
        case "already_revoked":
            return .alreadyRevoked
        case "already_delivered":
            return .alreadyDelivered
        case "unknown_reminder_id":
            return .unknownReminderId
        default:
            return .unavailable
        }
    }

    private static func pendingReminderSadPathResult(_ error: HarnVMError) -> PendingReminderMutationResult? {
        guard case .rpcError(_, let message, _) = error else { return nil }
        if message.contains("already_delivered") {
            return .alreadyDelivered
        }
        if message.contains("already_revoked") {
            return .alreadyRevoked
        }
        if message.contains("unknown_reminder_id") {
            return .unknownReminderId
        }
        return nil
    }
}
