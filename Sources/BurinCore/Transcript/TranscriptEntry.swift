//
//  TranscriptEntry.swift
//  BurinCore
//
//  Canonical transcript model shared by every Burin surface — CLI, TUI
//  bridge, and IDE (Agent sidebar / Agent mode / Pair-programming mode).
//  Collapse three independent
//  shapes (CLI's stderr-print state, TUI's `Map<string, ToolCallInfo>` +
//  `message.toolCalls[]`, GUI's `ChatEntry` enum) onto one observable
//  source of truth in BurinCore.
//
//  This file defines the value types only. The mutating store (apply-API,
//  AsyncStream of deltas, optional ObservableObject conformance) lives in
//  `TranscriptStore.swift` next door. Wire-format → mutation translation
//  is owned by Phase B2 (`TranscriptACPRouter`).
//
//  Cross-platform: Foundation only. No `import os`, no Combine, no
//  AppKit/SwiftUI. The model must compile and run identically on macOS,
//  Linux, and Windows so headless eval / CLI / TUI consumers stay aligned
//  with the GUI.
//

import Foundation

// MARK: - Transcript entry

/// A single visible row in the transcript timeline. Renderers walk
/// `TranscriptStore.entries` in order; each variant carries the full state
/// needed to render itself (no ambient lookup required).
///
/// `Identifiable.id` is a string-prefixed compound id so a heterogeneous
/// list of entries stays uniquely keyed for SwiftUI `ForEach` (UUIDs from
/// text/thinking entries can otherwise collide with future entry types).
public enum TranscriptEntry: Identifiable, Sendable, Equatable {
    case userMessage(UserMessageEntry)
    case assistantText(AssistantTextEntry)
    case thinking(ThinkingEntry)
    case reminder(ReminderEntry)
    case artifact(ArtifactEntry)
    case toolCall(ToolCallEntry)
    case compositionRun(CompositionRunEntry)
    case supervisionEvent(SupervisionEventEntry)
    case handoffEvent(HandoffEventEntry)
    case subagentSuspension(SubagentSuspensionEntry)
    case channelEmit(ChannelEmitEntry)
    case channelMatch(ChannelMatchEntry)
    case drainDecision(DrainDecisionEntry)
    case transcriptProjection(TranscriptProjectionEntry)
    case transcriptCompaction(TranscriptCompactionEntry)

    public var id: String {
        switch self {
        case .userMessage(let entry): return "user:\(entry.id.uuidString)"
        case .assistantText(let entry): return "asst:\(entry.id.uuidString)"
        case .thinking(let entry): return "think:\(entry.id.uuidString)"
        case .reminder(let entry): return "reminder:\(entry.id)"
        case .artifact(let entry): return "artifact:\(entry.id)"
        case .toolCall(let entry): return "tool:\(entry.id)"
        case .compositionRun(let entry): return "composition:\(entry.runID)"
        case .supervisionEvent(let entry): return "sup:\(entry.id.uuidString)"
        case .handoffEvent(let entry): return "handoff:\(entry.handoff.id)"
        case .subagentSuspension(let entry): return "subagent-suspension:\(entry.handle)"
        case .channelEmit(let entry): return "channel-emit:\(entry.eventId)"
        case .channelMatch(let entry): return "channel-match:\(entry.eventId):\(entry.triggerId):\(entry.bindingKey)"
        case .drainDecision(let entry): return "drain-decision:\(entry.pipelineId):\(entry.itemId):\(entry.decidedAtTurn)"
        case .transcriptProjection(let entry): return "transcript-projection:\(entry.id.uuidString)"
        case .transcriptCompaction(let entry): return "transcript-compaction:\(entry.id.uuidString)"
        }
    }

    /// Wall-clock time the entry first entered the transcript. Useful for
    /// per-turn rollups (B5/B6/B7) that need to bucket adjacent entries.
    public var startedAt: Date {
        switch self {
        case .userMessage(let entry): return entry.createdAt
        case .assistantText(let entry): return entry.createdAt
        case .thinking(let entry): return entry.createdAt
        case .reminder(let entry): return entry.createdAt
        case .artifact(let entry): return entry.createdAt
        case .toolCall(let entry): return entry.startedAt
        case .compositionRun(let entry): return entry.createdAt
        case .supervisionEvent(let entry): return entry.createdAt
        case .handoffEvent(let entry): return entry.createdAt
        case .subagentSuspension(let entry): return entry.createdAt
        case .channelEmit(let entry): return entry.createdAt
        case .channelMatch(let entry): return entry.createdAt
        case .drainDecision(let entry): return entry.createdAt
        case .transcriptProjection(let entry): return entry.createdAt
        case .transcriptCompaction(let entry): return entry.createdAt
        }
    }
}

// MARK: - Text-shaped entries

public struct UserMessageEntry: Identifiable, Sendable, Equatable {
    public let id: UUID
    public var text: String
    public let createdAt: Date

    public init(id: UUID = UUID(), text: String, createdAt: Date = Date()) {
        self.id = id
        self.text = text
        self.createdAt = createdAt
    }
}

public struct AssistantTextEntry: Identifiable, Sendable, Equatable {
    public let id: UUID
    public var text: String
    public var isStreaming: Bool
    public let createdAt: Date

    public init(id: UUID = UUID(), text: String = "", isStreaming: Bool = true, createdAt: Date = Date()) {
        self.id = id
        self.text = text
        self.isStreaming = isStreaming
        self.createdAt = createdAt
    }
}

public struct ThinkingEntry: Identifiable, Sendable, Equatable {
    public let id: UUID
    public var text: String
    public var isStreaming: Bool
    public let createdAt: Date

    public init(id: UUID = UUID(), text: String = "", isStreaming: Bool = true, createdAt: Date = Date()) {
        self.id = id
        self.text = text
        self.isStreaming = isStreaming
        self.createdAt = createdAt
    }
}

// MARK: - Reminder entry

/// A first-class system reminder emitted by Harn's reminder lifecycle.
/// Reminders are ambient context, not user text, assistant prose, or tool
/// output, so renderers keep them on their own transcript lane.
public struct ReminderEntry: Identifiable, Sendable, Equatable {
    public let reminderID: String
    public var body: String
    public var tags: [String]
    public var source: String?
    public var roleHint: String?
    public var renderedRole: String?
    public var firedAtTurn: Int?
    public var ttlTurnsRemaining: Int?
    public var dedupeKey: String?
    public let createdAt: Date

    public var id: String {
        if let dedupeKey = normalizedDedupeKey {
            return "dedupe:\(dedupeKey)"
        }
        return "id:\(reminderID)"
    }

    public var normalizedDedupeKey: String? {
        guard let dedupeKey = dedupeKey?.trimmingCharacters(in: .whitespacesAndNewlines),
              !dedupeKey.isEmpty else {
            return nil
        }
        return dedupeKey
    }

    public init(
        reminderID: String = UUID().uuidString,
        body: String,
        tags: [String] = [],
        source: String? = nil,
        roleHint: String? = nil,
        renderedRole: String? = nil,
        firedAtTurn: Int? = nil,
        ttlTurnsRemaining: Int? = nil,
        dedupeKey: String? = nil,
        createdAt: Date = Date()
    ) {
        self.reminderID = reminderID.isEmpty ? UUID().uuidString : reminderID
        self.body = body
        self.tags = tags
        self.source = source
        self.roleHint = roleHint
        self.renderedRole = renderedRole
        self.firedAtTurn = firedAtTurn
        self.ttlTurnsRemaining = ttlTurnsRemaining
        self.dedupeKey = dedupeKey
        self.createdAt = createdAt
    }
}

// MARK: - Subagent suspension entry

/// A delegated child agent that has reached a suspended checkpoint. The
/// transcript keeps this distinct from ordinary tool-call rows so hosts can
/// offer operator controls without scraping tool output or background-task
/// side state.
public struct SubagentSuspensionEntry: Identifiable, Sendable, Equatable {
    public enum State: String, Codable, Sendable, Equatable {
        case suspended
        case parked
        case resumed
        case cancelled
        case stale
        /// A child the runtime knows about but the IDE didn't record at
        /// checkpoint time — typically spawned cloud-side or after the
        /// parent persisted. Rendered with a distinct badge so operators
        /// can tell it apart from ordinary operator-suspended children.
        case discovered

        public var isActionable: Bool {
            switch self {
            case .suspended, .parked, .discovered: return true
            case .resumed, .cancelled, .stale: return false
            }
        }
    }

    public let handle: String
    public var sessionId: String?
    public var workerName: String?
    public var mode: String?
    public var reason: String
    public var conditions: ACPValue?
    public var autoResumeTrigger: ACPValue?
    public var snapshotRef: String?
    public var status: String?
    public var state: State
    public var createdAt: Date
    public var updatedAt: Date

    public var id: String { handle }

    public init(
        handle: String,
        sessionId: String? = nil,
        workerName: String? = nil,
        mode: String? = nil,
        reason: String,
        conditions: ACPValue? = nil,
        autoResumeTrigger: ACPValue? = nil,
        snapshotRef: String? = nil,
        status: String? = nil,
        state: State,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.handle = handle
        self.sessionId = sessionId
        self.workerName = workerName
        self.mode = mode
        self.reason = reason
        self.conditions = conditions
        self.autoResumeTrigger = autoResumeTrigger
        self.snapshotRef = snapshotRef
        self.status = status
        self.state = state
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

// Channel + drain audit entries live in
// `TranscriptEntry+ChannelsAndDrain.swift` so this file stays under the
// lint length ceiling.
