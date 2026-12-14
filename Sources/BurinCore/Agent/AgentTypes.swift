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
    /// Research mode — grounded read-only investigation with a DFS queue
    case research = "Research"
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

// MARK: - Pipeline Status (structured progress from Harn pipelines)

/// Rich status update from a Harn pipeline phase, rendered by the IDE as
/// progress bars, phase cards, and file-level indicators.
public struct PipelineStatus {
    public let phase: String
    public let description: String
    public var file: String?
    public var step: Int?
    public var total: Int?
    public var model: String?
    public var detail: String?
    public var result: String?
    public var metadata: [String: String]?

    public init(
        phase: String, description: String,
        file: String? = nil, step: Int? = nil, total: Int? = nil,
        model: String? = nil, detail: String? = nil, result: String? = nil,
        metadata: [String: String]? = nil
    ) {
        self.phase = phase
        self.description = description
        self.file = file
        self.step = step
        self.total = total
        self.model = model
        self.detail = detail
        self.result = result
        self.metadata = metadata
    }
}

// MARK: - Changed File

public struct ChangedFile {
    public let path: String
    public let toolName: String
    public let summary: String
    public let oldContent: String
    public let newContent: String
    public let existedBefore: Bool

    public init(
        path: String,
        toolName: String,
        summary: String,
        oldContent: String,
        newContent: String,
        existedBefore: Bool = true
    ) {
        self.path = path
        self.toolName = toolName
        self.summary = summary
        self.oldContent = oldContent
        self.newContent = newContent
        self.existedBefore = existedBefore
    }
}
