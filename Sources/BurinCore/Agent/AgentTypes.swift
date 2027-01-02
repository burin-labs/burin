//
//  AgentTypes.swift
//  BurinCore
//
//  Shared agent types: mode, progress, changed files.
//
//  Tool-surface tiering lives in Harn (lib/tools/surface.harn plus the
//  `defer_loading` / `tool_search` options on agent_loop). The Swift layer
//  no longer tracks which tools are "unlocked" — Harn decides per turn
//  which deferred tools to promote into the model's context.
//

import Foundation

// MARK: - Agent Mode

/// Controls the AI assistant's behavior
public enum AgentMode: String, CaseIterable, Codable {
    /// Full agent with tool use
    case agent = "Agent"
    /// Planning mode — analyzes and creates plans without executing changes
    case plan = "Plan"
    /// Ask questions — no tools, just conversation
    case ask = "Ask"
}

// MARK: - Agent Progress

/// Pipeline phase — what the agent is currently doing.
public enum AgentPhase: String, CaseIterable, Sendable {
    case planning = "Planning"
    case executing = "Executing"
    case scaffolding = "Scaffolding"
    case filling = "Filling"
    case verifying = "Verifying"
    case fixing = "Fixing"
}

/// Escalation display level — how aggressively the agent is trying to fix failures.
public enum AgentEscalationLevel: String, CaseIterable, Sendable {
    case autoFix = "Auto-fix"
    case targetedFix = "Targeted fix"
    case freshRetry = "Fresh retry"
}

public struct CompletedStep: Sendable {
    public let index: Int
    public let description: String
    public let toolName: String?
    public let durationSeconds: Int

    public init(index: Int, description: String, toolName: String?, durationSeconds: Int) {
        self.index = index
        self.description = description
        self.toolName = toolName
        self.durationSeconds = durationSeconds
    }
}

public struct AgentProgress: Sendable {
    public var currentStep: Int
    public var description: String
    public var toolName: String?
    public var startTime: Date
    public var routedModelName: String?
    public var completedSteps: [CompletedStep]
    public var lastStepStartTime: Date?
    public var phase: AgentPhase?
    public var escalationLevel: AgentEscalationLevel?
    public var rejectedEdits: Int
    public var fixCycle: Int?
    public var scaffoldFile: String?
    public var fillsCompleted: Int?
    public var fillsTotal: Int?
    /// Wall-clock instant of the most recent observable agent activity (a phase
    /// change, retry, parallel-item completion, pipeline progress, or any other
    /// event that produces a fresh `AgentProgress`). The IDE ages this to tell a
    /// silently-working long run apart from a hung one (heartbeat / liveness
    /// chip, mirrors TUI #2697). Defaults to the construction instant since each
    /// progress object *is* a fresh activity event. Foundation-only —
    /// `BurinCore` must stay cross-platform/Linux-safe.
    public var lastActivityAt: Date

    public var elapsedSeconds: Int {
        Int(Date().timeIntervalSince(startTime))
    }

    public init(
        currentStep: Int,
        description: String,
        toolName: String? = nil,
        startTime: Date,
        routedModelName: String? = nil,
        completedSteps: [CompletedStep] = [],
        lastStepStartTime: Date? = nil,
        phase: AgentPhase? = nil,
        escalationLevel: AgentEscalationLevel? = nil,
        rejectedEdits: Int = 0,
        fixCycle: Int? = nil,
        scaffoldFile: String? = nil,
        fillsCompleted: Int? = nil,
        fillsTotal: Int? = nil,
        lastActivityAt: Date = Date()
    ) {
        self.currentStep = currentStep
        self.description = description
        self.toolName = toolName
        self.startTime = startTime
        self.routedModelName = routedModelName
        self.completedSteps = completedSteps
        self.lastStepStartTime = lastStepStartTime
        self.phase = phase
        self.escalationLevel = escalationLevel
        self.scaffoldFile = scaffoldFile
        self.fillsCompleted = fillsCompleted
        self.fillsTotal = fillsTotal
        self.rejectedEdits = rejectedEdits
        self.fixCycle = fixCycle
        self.lastActivityAt = lastActivityAt
    }
}

// MARK: - Changed File

public struct ChangedFile: Equatable, Sendable {
    /// The step that wrote these bytes, when the host knows it.
    var toolCallID: String?
    public let path: String
    /// Where it is, however the tool call spelled the path.
    public var fullPath: String
    public private(set) var toolName: String
    public private(set) var summary: String
    public let oldContent: String
    public internal(set) var newContent: String
    public let existedBefore: Bool
    /// False for a file whose bytes are not text: `oldContent` can't bring it back.
    public var hadText = true
    /// What a deleted file was allowed to do, for putting it back.
    public var permissions: Int?
    /// Someone else wrote to the file between two of the agent's changes.
    public internal(set) var hasOtherChanges = false

    public init(
        path: String,
        fullPath: String? = nil,
        toolName: String,
        summary: String,
        oldContent: String,
        newContent: String,
        existedBefore: Bool = true
    ) {
        self.path = path
        self.fullPath = fullPath ?? path
        self.toolName = toolName
        self.summary = summary
        self.oldContent = oldContent
        self.newContent = newContent
        self.existedBefore = existedBefore
    }

    /// The text before and after. Nil when there was no file.
    public var before: String? { existedBefore ? oldContent : nil }
    public var after: String? { toolName == "delete_file" ? nil : newContent }

    /// Whether `next` starts from exactly what this one left.
    public func leadsTo(_ next: ChangedFile) -> Bool { next.hadText && Self.bytes(after) == Self.bytes(next.before) }

    /// Together one change, from before this one to after `next`.
    public func followed(by next: ChangedFile) -> ChangedFile {
        var both = self
        both.hasOtherChanges = hasOtherChanges || next.hasOtherChanges || !leadsTo(next)
        (both.toolName, both.summary, both.newContent) = (next.toolName, next.summary, next.newContent)
        both.permissions = next.permissions ?? permissions
        return both
    }

    public var changesNothing: Bool { hadText && Self.bytes(before) == Self.bytes(after) }

    static func bytes(_ text: String?) -> Data? { text.map { Data($0.utf8) } }
}

public extension Sequence where Element == ChangedFile {
    /// One change per file, in the order the files were first changed.
    func perFile() -> [ChangedFile] {
        var files: [ChangedFile] = []
        for change in self {
            if let index = files.firstIndex(where: { $0.fullPath == change.fullPath }) {
                files[index] = files[index].followed(by: change)
            } else {
                files.append(change)
            }
        }
        return files.filter { !$0.changesNothing }
    }
}
