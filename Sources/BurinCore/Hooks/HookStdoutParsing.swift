//
//  HookStdoutParsing.swift
//  BurinCore
//
//  Strict parsing for settings-backed hook stdout reminder envelopes.
//

import Foundation

private let hookStdoutParsingLogger = BurinLogger(subsystem: "com.burin.code", category: "Hooks")

struct HookStdoutParseResult {
    let reminders: [ReminderSpec]
    let warnings: [String]
}

private enum HookEnvelopeValidation {
    static let maxReminderCount = 8
    static let allowedTopLevelKeys: Set<String> = ["reminders", "blockedMessage", "blocked_message"]
    static let allowedReminderKeys: Set<String> = [
        "body",
        "tags",
        "dedupe_key",
        "ttl_turns",
        "preserve_on_compact",
        "propagate",
        "role_hint"
    ]
    static let deprecatedAdditionalContextKeys: Set<String> = ["additionalContext", "additional_context"]
}

extension HooksEngine {
    /// Parse a hook's stdout into typed reminders. Two formats are accepted:
    ///
    /// 1. **JSON envelope** (canonical) — `{"reminders": [{...}, ...]}` where
    ///    each entry matches the `ReminderSpec` schema. Per harn#1816, this is
    ///    the only future-safe shape; hook authors should adopt it.
    /// 2. **Plain text** (legacy compat) — a non-JSON stdout becomes a single
    ///    one-turn reminder with sensible defaults so trivial `echo "..."`
    ///    hooks keep working without forcing a rewrite. Tags include the hook
    ///    event name so renderers can group them.
    ///
    /// Malformed JSON envelopes do not fall back to plain text. Instead, the
    /// parser emits warnings so authors get a clear action item instead of a
    /// silently mis-shaped reminder.
    func parseHookStdoutReminders(stdout: String, event: HookEvent, hookCommand: String) -> [ReminderSpec] {
        parseHookStdout(stdout: stdout, event: event, hookCommand: hookCommand).reminders
    }

    func parseHookStdout(stdout: String, event: HookEvent, hookCommand: String) -> HookStdoutParseResult {
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return HookStdoutParseResult(reminders: [], warnings: [])
        }
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            guard let data = trimmed.data(using: .utf8) else {
                let warning = [
                    "Hook \(hookCommand) emitted non-UTF8 JSON stdout;",
                    "use UTF-8 text or a valid reminder envelope."
                ].joined(separator: " ")
                hookStdoutParsingLogger.warning("\(warning)")
                return HookStdoutParseResult(reminders: [], warnings: [warning])
            }

            if let warning = strictHookEnvelopeValidation(data: data, hookCommand: hookCommand) {
                hookStdoutParsingLogger.warning("\(warning)")
                return HookStdoutParseResult(reminders: [], warnings: [warning])
            }

            do {
                let envelope = try JSONDecoder().decode(HookStdoutEnvelope.self, from: data)
                return HookStdoutParseResult(
                    reminders: envelope.reminders.map { spec in
                        ReminderSpec(
                            contentOrigin: .host,
                            body: spec.body,
                            tags: spec.tags.isEmpty ? ["hook", event.rawValue] : spec.tags,
                            dedupeKey: spec.dedupeKey,
                            ttlTurns: spec.ttlTurns,
                            preserveOnCompact: spec.preserveOnCompact,
                            propagate: spec.propagate,
                            roleHint: spec.roleHint
                        )
                    },
                    warnings: []
                )
            } catch {
                let warning = [
                    "Hook \(hookCommand) emitted an invalid reminder envelope:",
                    "\(describeHookEnvelopeDecodeError(error))."
                ].joined(separator: " ")
                hookStdoutParsingLogger.warning("\(warning)")
                return HookStdoutParseResult(reminders: [], warnings: [warning])
            }
        }
        return HookStdoutParseResult(
            reminders: [.plainTextHookFallback(body: trimmed, event: event, hookCommand: hookCommand)],
            warnings: []
        )
    }

    private func strictHookEnvelopeValidation(data: Data, hookCommand: String) -> String? {
        let raw: Any
        do {
            raw = try JSONSerialization.jsonObject(with: data)
        } catch {
            return "Hook \(hookCommand) emitted invalid JSON stdout: \(error.localizedDescription)"
        }

        guard let object = raw as? [String: Any] else {
            return "Hook \(hookCommand) emitted a JSON array; use an object like {\"reminders\":[...]} instead."
        }

        let keys = Set(object.keys)
        let deprecatedKeys = keys.intersection(HookEnvelopeValidation.deprecatedAdditionalContextKeys)
        if !deprecatedKeys.isEmpty {
            return [
                "Hook \(hookCommand) used deprecated key",
                "\(deprecatedKeys.sorted().joined(separator: ", ")).",
                "Replace it with `reminders`; `additionalContext` was removed."
            ].joined(separator: " ")
        }

        let unknownTopLevelKeys = keys.subtracting(HookEnvelopeValidation.allowedTopLevelKeys)
        if !unknownTopLevelKeys.isEmpty {
            return [
                "Hook \(hookCommand) emitted unknown reminder-envelope keys:",
                "\(unknownTopLevelKeys.sorted().joined(separator: ", ")).",
                "Allowed keys: blockedMessage, blocked_message, reminders."
            ].joined(separator: " ")
        }

        guard object["reminders"] != nil else {
            return [
                "Hook \(hookCommand) emitted JSON stdout without a `reminders` field.",
                "Use plain text stdout for a single legacy reminder or emit {\"reminders\":[...]}."
            ].joined(separator: " ")
        }

        guard let reminderObjects = object["reminders"] as? [Any] else {
            return "Hook \(hookCommand) emitted `reminders` that is not an array."
        }

        if reminderObjects.count > HookEnvelopeValidation.maxReminderCount {
            return [
                "Hook \(hookCommand) emitted \(reminderObjects.count) reminders;",
                "the maximum is \(HookEnvelopeValidation.maxReminderCount)."
            ].joined(separator: " ")
        }

        for (index, rawReminder) in reminderObjects.enumerated() {
            guard let reminderObject = rawReminder as? [String: Any] else {
                return "Hook \(hookCommand) emitted reminder #\(index + 1) that is not an object."
            }

            let unknownReminderKeys = Set(reminderObject.keys).subtracting(HookEnvelopeValidation.allowedReminderKeys)
            if !unknownReminderKeys.isEmpty {
                return [
                    "Hook \(hookCommand) emitted reminder #\(index + 1) with unknown keys:",
                    unknownReminderKeys.sorted().joined(separator: ", ") + "."
                ].joined(separator: " ")
            }
        }

        return nil
    }

    private func describeHookEnvelopeDecodeError(_ error: Error) -> String {
        guard let decodingError = error as? DecodingError else {
            return error.localizedDescription
        }

        switch decodingError {
        case .typeMismatch(_, let context),
             .valueNotFound(_, let context),
             .keyNotFound(_, let context),
             .dataCorrupted(let context):
            let codingPath = context.codingPath.map(\.stringValue).joined(separator: ".")
            if codingPath.isEmpty {
                return context.debugDescription
            }
            return "\(context.debugDescription) at \(codingPath)"
        @unknown default:
            return decodingError.localizedDescription
        }
    }
}
