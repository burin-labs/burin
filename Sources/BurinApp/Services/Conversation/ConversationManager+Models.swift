// ConversationManager+Models.swift
// Chat entry and conversation-scoped state types used by the manager.

import BurinCore
import Combine
import Foundation
import SwiftUI

// MARK: - Chat Entry Types

enum ChatEntryKind {
    case userMessage
    case assistantText
    case plannerQuestion
    case plannerPlan
    case toolCall
    case thinkingStep
    case subAgentActivity
    case explorationResult
    /// Lightweight pipeline phase indicator (e.g. "Planning...", "Verifying...")
    case pipelinePhase
    /// Agent-emitted rich artifact (chart / diagram / table). The typed
    /// payload rides on `ChatEntry.artifact`; the renderer dispatches on
    /// the artifact `kind` and falls back to its degraded text form.
    case artifact
}

enum ChatEntryOrigin: String {
    case ideUser
    case transcript
    case system
}

enum ChatEntryStream: String {
    case conversation
    case activity
    case internalDebug
}

/// Lifecycle of a message sent mid-turn as a `session/prompt` steer:
///
/// - `pending` — the request is open; Harn has not inserted the message.
/// - `replacing` — withdrawn so new text can be sent under the same id.
/// - `revoking` — `$/cancel_request` sent; waiting for the withdrawal.
/// - `delivered` — Harn inserted it (`user_message` update or receipt).
/// - `failed` — the agent takes no steering or the request failed.
/// - `revoked` — withdrawn before insertion, by the person or a stop.
enum ChatEntryInjectState: String, Equatable, Codable {
    case pending
    case replacing
    case revoking
    case delivered
    case failed
    case revoked
}

struct ActiveLocalAgentSessionHandle {
    let registryID = UUID()
    let sessionID: String
    let baseURL: URL
    let apiKey: String?
    let client: LocalAgentServerClient
    var activeTaskID: String?
}

struct CanvasAgentContext {
    var canvasId: String
    var canvasName: String
    var associatedPath: String?
    var commentId: String?
    var commentBody: String?
    var commentState: String?
    var commentThreadId: String?
    var anchorX: Double?
    var anchorY: Double?
    var attachedElementIds: [String]
    var taskCardId: String?
    var taskTitle: String?
    var taskSummary: String?
}

struct ActiveSessionGoal: Equatable {
    var objective: String
    var acceptance: String?
    var verifyCommand: String?
    var updatedAt: String?

    init?(payload: [String: Any]) {
        guard let objective = Self.nonEmptyString(payload["objective"]) else { return nil }
        self.objective = objective
        self.acceptance = Self.nonEmptyString(payload["acceptance"])
        self.verifyCommand = Self.nonEmptyString(payload["verify_command"])
            ?? Self.nonEmptyString(payload["verifyCommand"])
        self.updatedAt = Self.nonEmptyString(payload["updated_at"])
            ?? Self.nonEmptyString(payload["updatedAt"])
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// What the rewind preview knows about files before anything changes.
enum TurnRewindFiles: Equatable {
    /// Harn is still being asked.
    case checking
    /// Harn's restore plan for the files this conversation changed.
    case plan(HarnWorkspaceCheckpointPlan)
    /// Files cannot be restored; the conversation still can. Plain words.
    case unavailable(String)
}

struct TurnRewindPreview: Identifiable, Equatable {
    var id: UUID { entryId }

    let entryId: UUID
    let conversationId: UUID
    /// The session that made the edits: planned against and forked from.
    /// Restore runs on the fork when it inherits file history, else here.
    let sessionId: String
    /// Harn's checkpoint boundary: the message id the turn was sent with.
    let boundaryId: String
    let fork: HarnSessionForkRequest
    let turnText: String
    let files: TurnRewindFiles

    /// Entries a restore would change, excluding files already as they were.
    var restorableEntries: [HarnWorkspaceCheckpointEntry] {
        guard case .plan(let plan) = files else { return [] }
        return plan.entries.filter { $0.action != .skip }
    }

    /// Whether to restore files without showing this preview, or nil to
    /// show it. A files rewind is always shown when it would keep a file,
    /// fail one, cannot check files, or cannot undo an outside effect.
    func unattendedChoice(_ confirmation: RewindConfirmation) -> Bool? {
        switch (confirmation, files) {
        case (.preview, _), (_, .checking), (.conversationAndFiles, .unavailable):
            return nil
        case (.conversationOnly, _):
            return false
        case (.conversationAndFiles, .plan(let plan)):
            let surprising = plan.entries.contains { $0.action == .refuse || $0.action == .fail }
            return surprising || !plan.irreversible.isEmpty ? nil : true
        }
    }
}

struct ChatEntry: Identifiable {
    let id: UUID
    var kind: ChatEntryKind
    var text: String
    var origin: ChatEntryOrigin = .system
    var stream: ChatEntryStream
    /// Presentation provenance. Live thinking also uses the debug stream,
    /// while restored debug entries include canonical runtime diagnostics.
    var isRestoredFromHistory = false
    var timestamp: Date = Date()
    var toolName: String?
    var toolInput: String?       // Human-readable summary (e.g. file path)
    var toolInputJson: String?   // Full JSON input for detail view
    var toolResult: String?
    var isToolError: Bool = false
    var isStreaming: Bool = false
    /// Live output that updates during tool execution (before final toolResult is set)
    var liveOutput: String?
    /// Structured file changes for agent diff preview (populated for change_summary entries)
    var fileChanges: [FileChange] = []
    /// Token usage and cost for this message (populated for assistant responses)
    var tokenUsage: MessageTokenUsage?
    /// True for messages generated during the planning phase (distinct visual style)
    var isPlanPhase: Bool = false
    /// True for internal pipeline steps only shown in debug mode
    var isInternalStep: Bool = false
    /// Expandable debug detail (full prompt/response text)
    var debugDetail: String?
    /// Wire `messageId` of a message sent mid-turn, set when it is sent.
    /// Reconciles the bubble against Harn's `user_message` update.
    var injectMessageId: String?
    var historyAnchor: HarnHistoryAnchor?
    /// Caller correlation is metadata; it never keys the conversation tree.
    var callerMessageId: String?
    /// Exact model-facing input bound before asynchronous turn preparation.
    var userTurnContent: UserTurnContent?
    /// A short action label the bubble shows in place of `text` when the host,
    /// not the person, composed the prompt ("Fix with AI · calc.py:3"). `text`
    /// stays the full prompt the model receives.
    var displayText: String?
    /// Pending-state machine for `injectMessageId`. See
    /// `ChatEntryInjectState` for the transition contract.
    var injectState: ChatEntryInjectState?
    /// Typed runtime-feedback advisory classification. Non-`nil` when this
    /// entry is a pace/decisive-write/required-tool nudge surfaced from Harn's
    /// `feedbackInjected` event. Drives the distinct icon/tint advisory bubble
    /// (vs. the generic "Warning:" assistant text). Entry `kind` stays
    /// `.assistantText` so the rest of the rendering pipeline is untouched.
    /// Set after construction by the agent delegate; the designated
    /// initializer below.
    var advisoryKind: RuntimeFeedbackAdvisoryKind?
    /// The typed pipeline notice this entry renders, when it is one. Carries
    /// the diagnostic code the transcript density filter classifies on; an
    /// entry without one is not a notice and is never hidden by density.
    var notice: TranscriptNotice?
    /// Typed agent-emitted artifact payload. Non-`nil` only when `kind`
    /// is `.artifact`; drives the chart / diagram / table renderer.
    var artifact: ArtifactEntry?

    struct MessageTokenUsage {
        var inputTokens: Int = 0
        var outputTokens: Int = 0
        var cacheReadTokens: Int = 0
        var cacheWriteTokens: Int = 0
        var costUSD: Double = 0.0
        var modelId: String?

        var totalTokens: Int { inputTokens + outputTokens }
    }

    init(
        id: UUID = UUID(),
        kind: ChatEntryKind,
        text: String,
        origin: ChatEntryOrigin = .system,
        stream: ChatEntryStream? = nil,
        timestamp: Date = Date(),
        toolName: String? = nil,
        toolInput: String? = nil,
        toolInputJson: String? = nil,
        toolResult: String? = nil,
        isToolError: Bool = false,
        isStreaming: Bool = false,
        liveOutput: String? = nil,
        fileChanges: [FileChange] = [],
        tokenUsage: MessageTokenUsage? = nil,
        isPlanPhase: Bool = false,
        isInternalStep: Bool = false,
        debugDetail: String? = nil,
        injectMessageId: String? = nil,
        injectState: ChatEntryInjectState? = nil,
        advisoryKind: RuntimeFeedbackAdvisoryKind? = nil,
        artifact: ArtifactEntry? = nil
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.origin = origin
        self.stream = stream ?? Self.defaultStream(for: kind)
        self.timestamp = timestamp
        self.toolName = toolName
        self.toolInput = toolInput
        self.toolInputJson = toolInputJson
        self.toolResult = toolResult
        self.isToolError = isToolError
        self.isStreaming = isStreaming
        self.liveOutput = liveOutput
        self.fileChanges = fileChanges
        self.tokenUsage = tokenUsage
        self.isPlanPhase = isPlanPhase
        self.isInternalStep = isInternalStep
        self.debugDetail = debugDetail
        self.injectMessageId = injectMessageId
        self.injectState = injectState
        self.advisoryKind = advisoryKind
        self.artifact = artifact
    }

    /// Burin's own line about how a turn ended: a failure, a stop, or a
    /// finish with nothing to read. It is the turn's outcome, so it rides the
    /// conversation stream the panel keeps after a run. On the activity stream
    /// a failed turn left only the collapsed trace card and no reason
    /// (bc#9981). The notice keeps it from counting as the model's reply.
    static func turnOutcomeNotice(
        _ text: String, level: TranscriptNoticeLevel, opensKeySettings: Bool = false
    ) -> ChatEntry {
        var entry = ChatEntry(kind: .assistantText, text: text)
        entry.origin = .system
        entry.stream = .conversation
        entry.notice = TranscriptNotice(text: text, level: level, opensKeySettings: opensKeySettings)
        return entry
    }

    /// The caveat under a finished turn whose changes no test checked.
    static let uncheckedFinishText = String(localized: "Not checked by tests")

    static func uncheckedFinishNotice() -> ChatEntry {
        turnOutcomeNotice(uncheckedFinishText, level: .info)
    }

    var isUncheckedFinishNotice: Bool {
        notice != nil && text == Self.uncheckedFinishText
    }

    /// Whether the goal was met, in the terminal app's words. `nil` when there
    /// was nothing to assess, as in an ordinary question.
    static func goalResultNotice(_ outcome: HarnACPValue?) -> ChatEntry? {
        let met = outcome?["requirements"]?["met_count"]?.intValue ?? 0
        let required = outcome?["requirements"]?["required_count"]?.intValue ?? 0
        let text: String
        switch outcome?["kind"]?.stringValue {
        case "achieved":
            text = L10n.Chat.goalMet
        case "partially_achieved":
            text = required > 0 ? L10n.Chat.goalPartlyMetCount(met, of: required) : L10n.Chat.goalPartlyMet
        case "not_achieved":
            text = required > 0 ? L10n.Chat.goalNotMetCount(met, of: required) : L10n.Chat.goalNotMet
        case "unknown":
            let reason = outcome?["reason"]?.stringValue ?? ""
            guard !["", "unassessed", "no_declared_requirements"].contains(reason) else { return nil }
            text = L10n.Chat.goalUnclear
        default:
            return nil
        }
        var entry = turnOutcomeNotice(text, level: text == L10n.Chat.goalMet ? .info : .warn)
        entry.notice?.code = TranscriptNoticeCode.burinGoalOutcome
        return entry
    }

    /// A line about the outcome that belongs to the reply above it.
    var isClosingNotice: Bool {
        isUncheckedFinishNotice || notice?.code == TranscriptNoticeCode.burinGoalOutcome
    }

    /// Text the model wrote for the reader, as opposed to Burin's notices.
    var isAssistantReply: Bool {
        kind == .assistantText && stream == .conversation && notice == nil
    }

    private static func defaultStream(for kind: ChatEntryKind) -> ChatEntryStream {
        switch kind {
        case .userMessage, .assistantText, .plannerQuestion, .plannerPlan, .artifact:
            return .conversation
        case .toolCall, .subAgentActivity, .explorationResult:
            return .activity
        case .thinkingStep, .pipelinePhase:
            return .internalDebug
        }
    }
}

// MARK: - Conversation Manager

// MARK: - Chat Mode

/// Controls the AI assistant's behavior mode
enum ChatMode: String, CaseIterable {
    /// Full agent with tool use — reads files, makes edits, runs commands
    case agent = "Agent"
    /// Research mode — grounded read-only investigation
    case research = "Research"
    /// Planning mode — analyzes and creates plans without executing changes
    case plan = "Plan"
    /// Architect mode — read-only design surface (read + emit_plan + save_user_pref)
    /// with runtime enforcement: edit, run, scaffold, ask_user, web, dashboard,
    /// and subagent tools are rejected by the Harn `policy.tools` ceiling.
    case architect = "Architect"
    /// Ask questions — no tools, just conversation about code
    case ask = "Ask"

    static let visibleCases: [ChatMode] = [.agent, .plan, .architect, .ask]

    var displayName: String {
        switch self {
        case .agent: return String(localized: "Agent")
        case .research: return String(localized: "Research")
        case .plan: return String(localized: "Plan")
        case .architect: return String(localized: "Architect")
        case .ask: return String(localized: "Ask")
        }
    }

    var icon: String {
        switch self {
        case .agent: return "hammer"
        case .research: return "magnifyingglass"
        case .plan: return "map"
        case .architect: return "ruler"
        case .ask: return "questionmark.bubble"
        }
    }

    var description: String {
        switch self {
        case .agent: return String(localized: "Full agent with tool use")
        case .research: return String(localized: "Grounded read-only investigation")
        case .plan: return String(localized: "Plan without executing")
        case .architect: return String(localized: "Design and explain — read-only, no edits or shell")
        case .ask: return String(localized: "Ask or research with read-only inspection")
        }
    }

    /// Mode accent from the generated theme pack, so every mode tracks the
    /// selected pack and scheme instead of a hand-maintained table.
    var accentColor: Color {
        themeAccent(BurinColors.modeAccents)
    }

    func themeAccent(_ accents: BurinThemeModeAccents) -> Color {
        switch self {
        case .agent: return accents.agent.swiftUIColor
        case .research: return accents.research.swiftUIColor
        case .plan: return accents.plan.swiftUIColor
        case .architect: return accents.architect.swiftUIColor
        case .ask: return accents.ask.swiftUIColor
        }
    }
}

/// Represents a file edit that can be undone/redone
struct FileEditRecord {
    let path: String
    let oldContent: String
    let newContent: String
}

@MainActor
final class ConversationRuntimeState: ObservableObject {
    var activeTranscriptHost: HarnHostServer?
    weak var activePresentationDelegate: IDEAgentDelegate?

    func clearTranscriptHost(ifCurrent host: HarnHostServer) {
        if activeTranscriptHost === host { activeTranscriptHost = nil }
    }
    @Published var isProcessing = false {
        didSet {
            if !isProcessing {
                activeTestbenchExecutionPlan = nil
            }
            if !isProcessing, inferenceSpeed?.isFinal == false {
                inferenceSpeed = nil
            }
        }
    }
    /// The immutable model source selected for the active local turn.
    @Published var activeTestbenchExecutionPlan: TestbenchExecutionPlan?
    @Published var activeExecutionState: ConversationExecutionState?
    @Published var estimatedTokensUsed = 0
    @Published var contextUsagePercent: Double = 0
    @Published var agentProgress: AgentProgress?
    @Published var pipelineTrace: PipelineTrace?
    /// The finished run's tokens and cost, for the "How the agent worked" header.
    @Published var pipelineRunUsage: PipelineRunUsage?
    @Published var isCancelling = false
    /// Latest end-of-turn sitrep from `agent/sitrep` (Harn v0.8.42+).
    /// `nil` while the sitrep is still resolving or when the feature is
    /// disabled in settings. The card view watches this and renders a
    /// muted 3-line CURRENT STATE / WORK DONE / NEXT ACTION block under
    /// the just-finished turn; it clears at the start of the next turn.
    @Published var sitrepCard: SitrepCard?
    /// Skills Harn has activated for the current or most-recent turn.
    /// Populated from `skill_activated` / `skill_scope_tools` session
    /// updates; consumed by the Tool Use chip row above the input.
    @Published var activeSkills: [ActiveSkill] = []
    /// Skill activation/load-state rows Harn emitted for the current or
    /// most-recent turn. Includes shown/omitted/eligible rows, not just
    /// loaded runtime skills.
    @Published var skillStates: [SkillStateSnapshot] = []
    /// Most recent tool-search event (BM25 or Anthropic native). Shown
    /// alongside the skill chips so users can see when the model
    /// searched for tools and which ones were promoted.
    @Published var lastToolSearch: ToolSearchSnapshot?
    /// Replacement text for a pending mid-turn message, held until Harn
    /// confirms the original was withdrawn.
    var pendingSteeringReplacements: [UUID: String] = [:]
    /// Harn's latest measured model-call speed. Drives the header speed chip.
    @Published var inferenceSpeed: HarnACPInferenceSpeedUpdateMetaHarn?
    /// Persistent expand/peek state for transcript tool-call rows (TUI #2699
    /// parity). Owned here so an expanded tool block or a pinned inline diff
    /// peek survives transcript re-renders and new events for the life of the
    /// conversation. BurinApp-local UI state — no BurinCore field is added.
    let toolCallExpansion = ToolCallExpansionStore()
}

enum ConversationExecutionState: Equatable {
    /// A local run has been accepted but its Harn bridge is not ready to
    /// receive steering yet.
    case localStarting
    case local
}

@MainActor
final class ConversationReviewState: ObservableObject {
    /// Drives presentation of the unified agent-edit review sheet. The edits
    /// themselves live in the shared `PendingEditsManager`, so this is purely a
    /// presentation flag.
    @Published var showDiffReview = false
}

@MainActor
final class ConversationAttachmentState: ObservableObject {
    @Published var pendingImages: [Data] = []
    var pendingPromptImageContent: [HarnValue] = []
    @Published var pendingResourceContent: String?
    /// Typed ACP content blocks for the next turn only, such as an embedded
    /// resource carrying a companion device's sketch manifest. They travel
    /// beside the page images while the user bubble shows only the sender's
    /// text. The conversation does not interpret them; Harn owns how each
    /// media type is read.
    var pendingPromptContentBlocks: [HarnValue] = []
    /// Conversation-scoped skill prompts loaded via the command palette.
    /// Unlike `pendingResourceContent`, these are prefixed on every
    /// subsequent user turn so manually loaded skills behave like a
    /// persistent session-level load within Burin's per-turn VM model.
    @Published var loadedSkillPrompts: [String] = []
}

@MainActor
final class ConversationQuestionState: ObservableObject {
    @Published var pending: PendingPlannerQuestion?
}

/// A finished run's tokens and cost, bound to the trace it was measured on.
/// Conversation-wide state outlives the run: clearing, switching, or attaching
/// another session publishes a different trace, which must not wear this one.
struct PipelineRunUsage: Equatable {
    let traceID: UUID
    let text: String

    func text(for trace: PipelineTrace) -> String? {
        trace.id == traceID ? text : nil
    }
}
