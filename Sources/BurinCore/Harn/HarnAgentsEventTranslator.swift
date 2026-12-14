//
//  HarnAgentsEventTranslator.swift
//  BurinCore
//
//  Translates Harn Agents API task stream events into canonical ACP
//  `session/update` notifications. This mirrors the Rust harn-serve ACP
//  adapter so managed tasks can reuse Burin's existing timeline and
//  supervision path.
//

import Foundation

public struct HarnAgentsEventTranslation: Sendable {
    public let notification: ACPNotification?
    public let lastEventID: String?
    public let isTerminal: Bool

    public init(notification: ACPNotification?, lastEventID: String?, isTerminal: Bool) {
        self.notification = notification
        self.lastEventID = lastEventID
        self.isTerminal = isTerminal
    }
}

public struct HarnAgentsEventTranslator: Sendable {
    private let decoder = JSONDecoder()

    public init() {}

    public func translate(_ event: HarnAgentsSSEEvent) -> HarnAgentsEventTranslation {
        let trimmed = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "[DONE]" else {
            return HarnAgentsEventTranslation(
                notification: nil,
                lastEventID: event.id,
                isTerminal: false
            )
        }

        guard let value = decodeACPValue(trimmed),
              let root = value.objectValue
        else {
            return HarnAgentsEventTranslation(
                notification: nil,
                lastEventID: event.id,
                isTerminal: false
            )
        }

        let lastEventID = event.id ?? Self.eventID(in: root)
        if root["method"]?.stringValue == ACPAgentNotification.sessionUpdate.rawValue,
           let params = root["params"] {
            return HarnAgentsEventTranslation(
                notification: ACPNotification(method: ACPAgentNotification.sessionUpdate.rawValue, params: params),
                lastEventID: lastEventID,
                isTerminal: Self.isTerminal(root)
            )
        }

        let unwrapped = Self.unwrapEnvelope(root)
        let eventType = Self.eventType(in: unwrapped, fallback: event.event)
        let notification = Self.annotateEventIdentity(
            makeSessionUpdate(eventType: eventType, object: unwrapped),
            eventID: lastEventID
        )
        return HarnAgentsEventTranslation(
            notification: notification,
            lastEventID: lastEventID,
            isTerminal: Self.isTerminal(unwrapped)
        )
    }

    private func decodeACPValue(_ text: String) -> ACPValue? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? decoder.decode(ACPValue.self, from: data)
    }

    private func makeSessionUpdate(eventType: String, object: [String: ACPValue]) -> ACPNotification? {
        switch normalizedType(eventType) {
        case "agent_message_chunk", "message", "message_delta", "agent_message_delta":
            return chunkNotification(
                sessionID: sessionID(in: object),
                update: .agentMessageChunk,
                text: messageText(in: object)
            )
        case "agent_thought_chunk", "thought", "thought_delta", "agent_thought_delta":
            return chunkNotification(
                sessionID: sessionID(in: object),
                update: .agentThoughtChunk,
                text: messageText(in: object)
            )
        case "tool_call":
            return toolCallNotification(object: object, terminal: false)
        case "tool_call_update":
            return toolCallNotification(object: object, terminal: true)
        case "plan":
            return planNotification(object: object)
        case "available_commands_update", "available_commands":
            return availableCommandsNotification(object: object)
        case "status", "task_status", "task_status_update",
             "task_started", "task_completed", "task_failed", "task_canceled",
             "task_cancelled", "session_created", "session_updated":
            return statusNotification(object: object)
        default:
            if let update = object["sessionUpdate"]?.stringValue,
               !update.isEmpty {
                return ACPNotification(
                    method: ACPAgentNotification.sessionUpdate.rawValue,
                    params: .object(withSessionID(sessionID(in: object), update: object))
                )
            }
            return nil
        }
    }

    private func chunkNotification(
        sessionID: String?,
        update: ACPSessionUpdate,
        text: String
    ) -> ACPNotification? {
        guard !text.isEmpty else { return nil }
        let params = withSessionID(sessionID, update: [
            "sessionUpdate": .string(update.rawValue),
            "content": .object([
                "type": .string("text"),
                "text": .string(text),
                "_meta": .object([
                    "harn": .object([
                        "visible_text": .string(text),
                        "visible_delta": .string(text)
                    ])
                ])
            ])
        ])
        return ACPNotification(method: ACPAgentNotification.sessionUpdate.rawValue, params: .object(params))
    }

    private func toolCallNotification(
        object: [String: ACPValue],
        terminal: Bool
    ) -> ACPNotification? {
        let toolCallID = firstString(object, ["toolCallId", "tool_call_id", "id", "tool_use_id"]) ?? ""
        let title = firstString(object, ["title", "toolName", "tool_name", "name"]) ?? ""
        let status = normalizedStatus(
            firstString(object, ["status", "state"]),
            fallback: terminal ? "completed" : "pending"
        )
        var update: [String: ACPValue] = [
            "sessionUpdate": .string(terminal ? ACPSessionUpdate.toolCallUpdate.rawValue : ACPSessionUpdate.toolCall.rawValue),
            "toolCallId": .string(toolCallID),
            "title": .string(title),
            "status": .string(status)
        ]
        if let kind = firstString(object, ["kind", "toolKind", "tool_kind"]) {
            update["kind"] = .string(kind)
        }
        if let rawInput = firstValue(object, ["rawInput", "raw_input", "input", "arguments"]) {
            update["rawInput"] = rawInput
        }
        if let rawOutput = firstValue(object, ["rawOutput", "raw_output", "output", "result"]) {
            update["rawOutput"] = rawOutput
        }
        if let error = firstString(object, ["error", "errorMessage", "error_message"]) {
            update["error"] = .string(error)
        }
        // Harn's typed record of whether the call ran at all. The transcript
        // router drops a call Harn deferred or skipped, and without this the
        // rebuilt update carries no evidence of it.
        if let receipt = firstValue(object, ["dispatch_receipt", "dispatchReceipt"]) {
            update["dispatch_receipt"] = receipt
        }
        let params = withSessionID(sessionID(in: object), update: update)
        return ACPNotification(method: ACPAgentNotification.sessionUpdate.rawValue, params: .object(params))
    }

    private func planNotification(object: [String: ACPValue]) -> ACPNotification? {
        guard let plan = firstValue(object, ["plan", "steps", "items", "tasks"]) else { return nil }
        let params = withSessionID(sessionID(in: object), update: [
            "sessionUpdate": .string(ACPSessionUpdate.plan.rawValue),
            "plan": plan
        ])
        return ACPNotification(method: ACPAgentNotification.sessionUpdate.rawValue, params: .object(params))
    }

    private func availableCommandsNotification(object: [String: ACPValue]) -> ACPNotification? {
        guard let commands = firstValue(object, ["commands", "availableCommands", "available_commands"]) else {
            return nil
        }
        // The wire field is ACP's `availableCommands`; Harn's typed
        // `available_commands_update` decoder requires it by that name, so
        // the managed producer's `commands` is renamed here, at the seam that
        // projects Harn Agents events onto ACP, not tolerated downstream.
        let params = withSessionID(sessionID(in: object), update: [
            "sessionUpdate": .string(ACPSessionUpdate.availableCommandsUpdate.rawValue),
            "availableCommands": commands
        ])
        return ACPNotification(method: ACPAgentNotification.sessionUpdate.rawValue, params: .object(params))
    }

    private func statusNotification(object: [String: ACPValue]) -> ACPNotification? {
        var update: [String: ACPValue] = [
            "sessionUpdate": .string("log"),
            "_meta": .object([
                "harn": .object([
                    "level": .string("info"),
                    "message": .string("")
                ])
            ])
        ]
        if let status = object["status"] {
            update = Self.setHarnMetaValue("status", status, in: update)
        }
        let params = withSessionID(sessionID(in: object), update: update)
        return ACPNotification(method: ACPAgentNotification.sessionUpdate.rawValue, params: .object(params))
    }

    private func messageText(in object: [String: ACPValue]) -> String {
        if let value = firstString(object, ["content", "text", "delta"]) {
            return value
        }
        if let content = object["content"]?.objectValue,
           let text = firstString(content, ["text", "delta", "visible_delta", "visible_text"]) {
            return text
        }
        if let update = object["update"]?.objectValue {
            return messageText(in: update)
        }
        if let message = object["message"]?.objectValue {
            if let content = firstString(message, ["content", "text"]) {
                return content
            }
            if let parts = message["parts"]?.arrayValue {
                return parts.compactMap { part in
                    guard let partObject = part.objectValue,
                          partObject["type"]?.stringValue == "text"
                    else { return nil }
                    return partObject["text"]?.stringValue
                }.joined()
            }
        }
        return ""
    }

    private func sessionID(in object: [String: ACPValue]) -> String? {
        firstString(object, ["sessionId", "session_id", "contextId", "context_id", "taskId", "task_id"])
    }

    private func withSessionID(_ sessionID: String?, update: [String: ACPValue]) -> [String: ACPValue] {
        var params: [String: ACPValue] = ["update": .object(update)]
        if let sessionID, !sessionID.isEmpty {
            params["sessionId"] = .string(sessionID)
        }
        return params
    }

    private func normalizedType(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ".", with: "_")
            .replacingOccurrences(of: "-", with: "_")
            .lowercased()
    }

    private func normalizedStatus(_ raw: String?, fallback: String) -> String {
        let normalized = raw.map(normalizedType) ?? fallback
        switch normalized {
        case "running", "working", "started":
            return "in_progress"
        case "succeeded", "success", "done":
            return "completed"
        case "errored", "error":
            return "failed"
        default:
            return normalized.isEmpty ? fallback : normalized
        }
    }

    private func firstString(_ object: [String: ACPValue], _ keys: [String]) -> String? {
        for key in keys {
            if let value = object[key]?.stringValue, !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private func firstValue(_ object: [String: ACPValue], _ keys: [String]) -> ACPValue? {
        for key in keys {
            if let value = object[key] {
                return value
            }
        }
        return nil
    }

    private static func setHarnMetaValue(
        _ key: String,
        _ value: ACPValue,
        in update: [String: ACPValue]
    ) -> [String: ACPValue] {
        var next = update
        var meta = next["_meta"]?.objectValue ?? [:]
        var harn = meta["harn"]?.objectValue ?? [:]
        harn[key] = value
        meta["harn"] = .object(harn)
        next["_meta"] = .object(meta)
        return next
    }

    private static func eventType(in object: [String: ACPValue], fallback: String?) -> String {
        object["type"]?.stringValue
            ?? object["event"]?.stringValue
            ?? object["sessionUpdate"]?.stringValue
            ?? object["update"]?.objectValue?["sessionUpdate"]?.stringValue
            ?? fallback
            ?? ""
    }

    private static func eventID(in object: [String: ACPValue]) -> String? {
        for key in ["eventId", "event_id", "cursor", "index", "sequence"] {
            if let value = object[key]?.stringValue, !value.isEmpty {
                return value
            }
            if let intValue = object[key]?.intValue {
                return String(intValue)
            }
        }
        return nil
    }

    private static func unwrapEnvelope(_ object: [String: ACPValue]) -> [String: ACPValue] {
        if let result = object["result"]?.objectValue {
            return unwrapEnvelope(result)
        }
        if let payload = object["payload"]?.objectValue {
            var merged = payload
            for key in ["type", "event", "taskId", "task_id", "sessionId", "session_id"] where merged[key] == nil {
                merged[key] = object[key]
            }
            return unwrapEnvelope(merged)
        }
        if let update = object["update"]?.objectValue,
           update["sessionUpdate"] != nil {
            return update.merging(
                ["sessionId": object["sessionId"] ?? .null],
                uniquingKeysWith: { current, _ in current }
            )
        }
        return object
    }

    private static func annotateEventIdentity(
        _ notification: ACPNotification?,
        eventID: String?
    ) -> ACPNotification? {
        guard let notification,
              let eventID,
              !eventID.isEmpty,
              var params = notification.params?.objectValue,
              let update = params["update"]?.objectValue
        else { return notification }
        params["update"] = .object(setHarnMetaValue(
            "eventId",
            .string(eventID),
            in: update
        ))
        return ACPNotification(method: notification.method, params: .object(params))
    }

    private static func isTerminal(_ object: [String: ACPValue]) -> Bool {
        let statusObject = object["status"]?.objectValue
        let rawStatus = statusObject?["state"]?.stringValue
            ?? object["status"]?.stringValue
            ?? object["state"]?.stringValue
        guard let rawStatus else { return false }
        let normalized = rawStatus
            .replacingOccurrences(of: ".", with: "_")
            .replacingOccurrences(of: "-", with: "_")
            .lowercased()
        return ["completed", "failed", "cancelled", "canceled", "succeeded"].contains(normalized)
    }
}
