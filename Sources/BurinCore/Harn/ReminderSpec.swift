//
//  ReminderSpec.swift
//  BurinCore
//
//  Canonical wire shape for the `session/remind` bridge notification.
//  Mirrors Harn's `ReminderSpec` (harn#1816) one-for-one and is consumed
//  by `HarnVMBridge.sendReminder(spec:)`. Harn derives lifecycle-only
//  fields such as source/id when the reminder is accepted, so this type
//  contains only host-supplied input fields.
//

import Foundation

/// Where a reminder propagates within the agent's session graph.
///
/// Mirrors the `propagate` field on Harn's `system_reminder` transcript
/// envelope (harn#1816). Encoded as a lowercase string.
public enum ReminderPropagate: String, Codable, Sendable, Equatable {
    /// Propagate to the current session and any descendants/forks.
    case all
    /// Stay scoped to the current session only.
    case session
    /// Single-turn ephemeral; not preserved on fork or replay.
    case none
}

/// Hint for how a reminder should be presented to the model. Maps to
/// the `role_hint` slot on the `system_reminder` lifecycle envelope.
public enum ReminderRoleHint: String, Codable, Sendable, Equatable {
    /// Surface as a "system" role message in the transcript.
    case system
    /// Surface as a developer-channel message (Harn's default for
    /// stdlib-emitted reminders).
    case developer
    /// Surface as a user-block message (advisory context the model can
    /// reference but the transcript renders distinctly from real user input).
    case userBlock = "user_block"
    /// Volatile context rendered after the stable prefix with a cache
    /// breakpoint so dynamic reminders do not invalidate system/tool caching.
    case ephemeralCache = "ephemeral_cache"
}

/// Host-side provenance guard for content crossing the reminder boundary.
/// This value is intentionally not serialized: Harn's wire schema already
/// defines reminders as host-originated, while Burin uses the marker to stop
/// user keystrokes from being mislabeled before they reach that schema.
public enum ReminderContentOrigin: Sendable, Equatable {
    case host
    case user
}

/// Host-side delivery timing for `session/remind`.
public enum ReminderDeliveryMode: String, Codable, CaseIterable, Sendable, Equatable {
    /// Drain before the next tool dispatch and skip that pending tool batch.
    case interruptImmediate = "interrupt_immediate"
    /// Drain at the next loop boundary so the model sees the reminder.
    case finishStep = "finish_step"
    /// Record in the transcript audit only; the model will not see it.
    case auditOnly = "audit_only"
}

/// Host-originated payload for the `session/remind` bridge notification.
///
/// Mirrors Harn's `ReminderSpec` (harn#1816) one-for-one and serializes to
/// the wire envelope consumed by `crates/harn-vm/src/bridge.rs`. Snake-case
/// JSON keys match the Harn input schema; lifecycle metadata is added by
/// Harn after validation.
public struct ReminderSpec: Codable, Sendable, Equatable {
    /// Required local provenance. Excluded from the Harn wire envelope.
    public var contentOrigin: ReminderContentOrigin = .host
    /// Optional host-supplied id. When present, Harn preserves it in the
    /// eventual `system_reminder` update so hosts can reconcile pending UI.
    public var id: String?
    /// Required reminder body (the text the model will see).
    public var body: String
    /// Tags the reminder is filed under. Useful for dedupe/clear by tag.
    public var tags: [String]
    /// Optional dedupe key — a second reminder with the same key replaces
    /// the first instead of stacking.
    public var dedupeKey: String?
    /// Optional time-to-live in agent turns. `nil` = persists indefinitely
    /// until cleared.
    public var ttlTurns: Int?
    /// Whether the reminder should survive a transcript compaction event.
    public var preserveOnCompact: Bool
    /// Propagation scope (see `ReminderPropagate`).
    public var propagate: ReminderPropagate
    /// Role hint (see `ReminderRoleHint`).
    public var roleHint: ReminderRoleHint

    public init(
        contentOrigin: ReminderContentOrigin,
        id: String? = nil,
        body: String,
        tags: [String] = [],
        dedupeKey: String? = nil,
        ttlTurns: Int? = nil,
        preserveOnCompact: Bool = false,
        propagate: ReminderPropagate = .session,
        roleHint: ReminderRoleHint = .developer
    ) {
        self.contentOrigin = contentOrigin
        self.id = id
        self.body = body
        self.tags = tags
        self.dedupeKey = dedupeKey
        self.ttlTurns = ttlTurns
        self.preserveOnCompact = preserveOnCompact
        self.propagate = propagate
        self.roleHint = roleHint
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case id, body, tags, dedupeKey, ttlTurns, preserveOnCompact, propagate, roleHint
    }

    /// Hook authors writing JSON by hand routinely omit defaults (especially
    /// `tags`, `preserve_on_compact`, `propagate`, and `role_hint`). The
    /// auto-synthesized decoder would reject those payloads as malformed even
    /// though the documented schema treats them as optional with sensible
    /// defaults. Custom decode keeps the wire shape forgiving while encode
    /// still emits the full envelope.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id)
        body = try container.decode(String.self, forKey: .body)
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        dedupeKey = try container.decodeIfPresent(String.self, forKey: .dedupeKey)
        ttlTurns = try container.decodeIfPresent(Int.self, forKey: .ttlTurns)
        preserveOnCompact = try container.decodeIfPresent(Bool.self, forKey: .preserveOnCompact) ?? false
        propagate = try container.decodeIfPresent(ReminderPropagate.self, forKey: .propagate) ?? .session
        roleHint = try container.decodeIfPresent(ReminderRoleHint.self, forKey: .roleHint) ?? .developer
        contentOrigin = .host
    }

    /// Build a single-turn dev-channel reminder out of a plain-text hook
    /// stdout body. Used when a settings-backed hook prints free-form text
    /// instead of the canonical `{"reminders": [...]}` envelope so the
    /// minimal `echo "..."` hook keeps working without forcing a rewrite.
    public static func plainTextHookFallback(
        body: String,
        event: HookEvent,
        hookCommand: String
    ) -> ReminderSpec {
        ReminderSpec(
            contentOrigin: .host,
            body: body,
            tags: ["hook", event.rawValue],
            dedupeKey: "hook/\(event.rawValue)/\(hookCommand.prefix(40))",
            ttlTurns: 1,
            preserveOnCompact: false,
            propagate: .session,
            roleHint: .developer
        )
    }

    /// Aggregate hook warnings (from non-zero, non-blocking exits or
    /// envelope parse diagnostics) into a single dev-channel reminder so
    /// the model sees one consolidated nudge per hook event instead of N
    /// separate ones.
    public static func hookWarningAggregate(
        warnings: [String],
        event: HookEvent
    ) -> ReminderSpec {
        ReminderSpec(
            contentOrigin: .host,
            body: warnings.joined(separator: "\n"),
            tags: ["hook", "warning", event.rawValue],
            dedupeKey: "hook/\(event.rawValue)/warnings",
            ttlTurns: 1,
            preserveOnCompact: false,
            propagate: .session,
            roleHint: .developer
        )
    }
}
