// TranscriptEntry+ToolCall.swift
// Canonical tool-call lifecycle and command audit value types.

import Foundation

// MARK: - Tool-call entry

/// Lifecycle of a single tool call as it flows through the agent loop. The
/// canonical phases (parsing → pendingExecution → executing →
/// completed/failed) match the H3/H4 Harn event surface byte-for-byte;
/// the auxiliary `parseAborted` slot lets renderers distinguish "the
/// model abandoned a candidate text-mode call" from "the call ran and
/// failed".
///
/// Older harn binaries that only emit completed `tool_call` envelopes
/// land directly in `.executing` (via the canonical `pending` /
/// `in_progress` status) and then transition to `.completed` /
/// `.failed`. No legacy renderer regression is introduced because the
/// pre-execution phases are simply skipped.
public enum ToolCallLifecycle: String, Sendable, Equatable, Codable {
    /// H3/H4: the model started writing a tool call but the arguments are
    /// still streaming. Renderers usually show a spinner + the partial
    /// args buffer.
    case parsing
    /// Arguments parsed; awaiting dispatch (e.g. permission check, queue
    /// slot). Mapped to ACP `pending`.
    case pendingExecution = "pending_execution"
    /// Tool dispatched to its executor. Mapped to ACP `in_progress`.
    case executing
    /// Terminal: tool succeeded. Mapped to ACP `completed`.
    case completed
    /// Terminal: tool failed. The `error` field carries the structured
    /// category + message. Mapped to ACP `failed`.
    case failed
    /// The person stopped the turn before this call settled.
    case stopped
    /// Terminal: a text-mode candidate (H3) was abandoned before the
    /// args completed. Renderers fold this into the rolled-up "k aborted
    /// candidates" line rather than displaying the half-written body.
    case parseAborted = "parse_aborted"

    /// `true` if the lifecycle has reached a terminal state — useful for
    /// drawing rollup separators and stopping per-call timers.
    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .stopped, .parseAborted: return true
        case .parsing, .pendingExecution, .executing: return false
        }
    }
}

/// Snapshot of a Harn command-runner v2 envelope (issue burin-labs/harn#823)
/// extracted onto a tool-call entry so renderers can show pid/handle,
/// duration, exit code, output artifact paths, and a short inline preview
/// without re-parsing `rawOutput` on every redraw. Populated from
/// `rawOutput` whenever it carries the v2 shape (`command_id` is the
/// stable marker).
///
/// `status` is the raw v2 string — `"completed"`, `"running"`,
/// `"timed_out"`, `"killed"`, `"blocked"`, `"spawn_failed"`, etc. — kept
/// verbatim so future v2 statuses (issue #824 policy outcomes
/// `"dry_run"` / `"explain_only"`) flow through without code changes.
public struct CommandLifecycleSummary: Sendable, Equatable, Codable {
    /// Raw v2 status. Renderers map this to a status badge separately
    /// from `ToolCallLifecycle` so a tool call whose Harn-side dispatch
    /// has technically `completed` can still display a `running` /
    /// `killed` / `timed_out` chip from the underlying command result.
    public var status: String
    public var commandID: String?
    public var auditID: String?
    public var pid: Int?
    public var processGroupID: Int?
    /// Long-running handle (issue #823). When non-nil and `status ==
    /// "running"`, renderers show a Cancel affordance wired to
    /// `process.cancel`.
    public var handleID: String?
    public var startedAt: Date?
    public var endedAt: Date?
    public var durationMs: UInt64?
    public var exitCode: Int?
    /// POSIX signal number when the process was killed by signal,
    /// otherwise nil. `signalName` carries the textual form
    /// (`"SIGTERM"`, `"SIGKILL"`) when Harn provides it.
    public var signal: Int?
    public var signalName: String?
    public var timedOut: Bool
    public var killed: Bool
    /// Display-friendly command string. May be the shell command
    /// or a joined argv. Empty when neither was supplied.
    public var displayCommand: String?
    public var cwd: String?
    public var shellID: String?
    /// Capture mode: `"argv"` or `"shell"`. Surfaced as a small chip
    /// so users can tell which path the command took.
    public var mode: String?
    /// Absolute filesystem path to the combined output artifact.
    public var outputPath: String?
    public var stdoutPath: String?
    public var stderrPath: String?
    public var lineCount: Int?
    public var byteCount: Int?
    public var outputSHA256: String?
    /// Bounded inline preview (head + small tail). The renderer may
    /// further trim this for layout but never extends it — large output
    /// stays artifact-backed.
    public var inlinePreview: String?
    /// Sandbox metadata reported by the runner (`"none"`,
    /// `"sandbox-exec"`, `"landlock"`, etc.).
    public var sandboxKind: String?
    public var sandboxEnforced: Bool?

    public init(
        status: String,
        commandID: String? = nil,
        auditID: String? = nil,
        pid: Int? = nil,
        processGroupID: Int? = nil,
        handleID: String? = nil,
        startedAt: Date? = nil,
        endedAt: Date? = nil,
        durationMs: UInt64? = nil,
        exitCode: Int? = nil,
        signal: Int? = nil,
        signalName: String? = nil,
        timedOut: Bool = false,
        killed: Bool = false,
        displayCommand: String? = nil,
        cwd: String? = nil,
        shellID: String? = nil,
        mode: String? = nil,
        outputPath: String? = nil,
        stdoutPath: String? = nil,
        stderrPath: String? = nil,
        lineCount: Int? = nil,
        byteCount: Int? = nil,
        outputSHA256: String? = nil,
        inlinePreview: String? = nil,
        sandboxKind: String? = nil,
        sandboxEnforced: Bool? = nil
    ) {
        self.status = status
        self.commandID = commandID
        self.auditID = auditID
        self.pid = pid
        self.processGroupID = processGroupID
        self.handleID = handleID
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.durationMs = durationMs
        self.exitCode = exitCode
        self.signal = signal
        self.signalName = signalName
        self.timedOut = timedOut
        self.killed = killed
        self.displayCommand = displayCommand
        self.cwd = cwd
        self.shellID = shellID
        self.mode = mode
        self.outputPath = outputPath
        self.stdoutPath = stdoutPath
        self.stderrPath = stderrPath
        self.lineCount = lineCount
        self.byteCount = byteCount
        self.outputSHA256 = outputSHA256
        self.inlinePreview = inlinePreview
        self.sandboxKind = sandboxKind
        self.sandboxEnforced = sandboxEnforced
    }

    /// `true` when the command is still alive on the host and has a
    /// cancellable handle. Drives the visibility of the Cancel button
    /// in transcript renderers.
    public var isBackgroundRunning: Bool {
        status == "running" && handleID != nil
    }

    /// `true` when the command ran (or was refused) but did not succeed: a
    /// non-zero exit, a timeout, a kill or signal, a block, or a spawn failure.
    /// The tool call itself still arrives as lifecycle `.completed`, so a
    /// surface that folds rows by lifecycle alone would hide the failure.
    public var reportsAbnormalOutcome: Bool {
        if timedOut || killed || signal != nil {
            return true
        }
        if let exitCode, exitCode != 0 {
            return true
        }
        switch status {
        case "completed", "succeeded", "running", "queued":
            return false
        default:
            return !status.isEmpty
        }
    }

    /// Human-readable display badge (sentence-cased) so each surface can
    /// avoid duplicating a status mapping. Unknown future statuses pass
    /// through verbatim — better than a generic fallback so the user
    /// still sees the wire value.
    public var displayStatus: String {
        switch status {
        case "completed": return "Completed"
        case "running": return "Running"
        case "queued": return "Queued"
        case "timed_out": return "Timed out"
        case "killed": return "Killed"
        case "blocked": return "Blocked"
        case "spawn_failed": return "Spawn failed"
        case "dry_run": return "Dry run"
        case "explain_only": return "Explain only"
        default:
            return status.isEmpty ? "Unknown" : status
        }
    }
}

/// Categorized failure for a `ToolCallLifecycle.failed` entry, pairing Harn's
/// wire category with the human-readable message it travels with.
///
/// The vocabulary itself is **not** ours. Harn owns it, and
/// `HarnProtocol.generated.swift` carries it verbatim from that release's
/// `spec/protocol-artifacts`, so `Category` is an alias rather than a
/// hand-maintained copy. A copy is how the two drifted: this enum listed ten
/// cases while the generated one listed thirteen, and `parse_aborted`,
/// `resource_busy`, and `abandoned_at_loop_exit` all decoded to `.unknown` —
/// rendered as a bare "error" — even though our own Rust surface
/// (`session-core/src/stop_class.rs`) has classified them for releases. Aliasing
/// means the next category Harn adds arrives with the regenerated bindings and
/// breaks the exhaustive switches that must decide something about it, instead
/// of silently landing in `.unknown`.
///
/// A category Harn adds *after* the bindings we vendor still collapses to
/// `.unknown` rather than failing the decode.
public struct ToolCallError: Sendable, Equatable, Codable {
    public typealias Category = HarnToolCallErrorCategory

    public var category: Category
    public var message: String

    public init(category: Category, message: String) {
        self.category = category
        self.message = message
    }

    /// Forgiving constructor for the wire-decode path used by B2: an
    /// unrecognized `rawCategory` lands on `.unknown` rather than failing
    /// the whole envelope decode.
    public init(rawCategory: String?, message: String) {
        self.category = rawCategory.flatMap(Category.init(rawValue:)) ?? .unknown
        self.message = message
    }
}

/// One row in the transcript representing a tool call. The model is
/// deliberately wide so every renderer can satisfy its own design
/// (rolled-up summary, per-call line, raw-input verbose dump) without
/// reaching outside this struct.
///
/// `id` is the ACP `toolCallId` (string) — the canonical correlation key
/// harn ships on every `tool_call` / `tool_call_update` envelope. Reusing
/// it here means update events can locate their target without an
/// auxiliary lookup table.
///
/// All optional fields default to nil so an entry created from a partial
/// update (e.g. an early `tool_call_update` that arrived before the
/// initial `tool_call`) renders gracefully — Phase B2 fills in additional
/// fields as they stream in.
public struct ToolCallEntry: Identifiable, Sendable, Equatable {
    public let id: String
    /// Distinguishes a new call from an older call that reused its wire ID.
    public var instanceID = UUID()
    public var name: String
    /// Display title harn supplies on the canonical `tool_call` envelope.
    /// Falls back to `name` when absent.
    public var title: String?
    public var kind: ACPToolKind?
    public var executor: ACPToolExecutor?
    public var lifecycle: ToolCallLifecycle
    /// Fully-decoded JSON body of the tool's arguments. Populated once the
    /// args have finished streaming (or on an instantly-complete call).
    public var rawInput: ACPValue?
    /// Partial text buffer harn ships during the parsing phase
    /// (H3/H4 streaming args). Cleared once `rawInput` is populated.
    public var rawInputPartial: String?
    /// Fully-decoded JSON body of the tool's return value, on terminal
    /// updates only.
    public var rawOutput: ACPValue?
    public var error: ToolCallError?
    /// Total wall-clock from the parse-to-execution boundary to the
    /// terminal update (H1). Filled by harn v0.7.40+ on completed/failed
    /// updates only; Phase B2 leaves it nil for legacy events.
    public var totalDurationMs: UInt64?
    /// Inner host/builtin/MCP dispatch window only (H1).
    public var executionDurationMs: UInt64?
    /// Parsed Harn command-runner v2 envelope (issue #445). Populated
    /// whenever `rawOutput` carries a v2 shape (`command_id` is the
    /// stable marker); nil for non-`run` tool calls. Renderers drive the
    /// status-badge / pid / duration / output-link / cancel-button
    /// layout from this struct so the v2 fields stay in one place.
    public var command: CommandLifecycleSummary?
    /// Audit metadata attached by `std/llm/tool_middleware` layers. The
    /// `summary` slot is the canonical user-facing one-liner; renderers
    /// (CLI, TUI, IDE chip strip) read it preferentially over the raw
    /// arg-summary fallback.
    public var audit: ToolCallAudit?
    public var startedAt: Date
    public var endedAt: Date?

    // swiftlint:disable:next function_default_parameter_at_end
    public init(
        id: String,
        name: String,
        title: String? = nil,
        kind: ACPToolKind? = nil,
        executor: ACPToolExecutor? = nil,
        lifecycle: ToolCallLifecycle,
        rawInput: ACPValue? = nil,
        rawInputPartial: String? = nil,
        rawOutput: ACPValue? = nil,
        error: ToolCallError? = nil,
        totalDurationMs: UInt64? = nil,
        executionDurationMs: UInt64? = nil,
        command: CommandLifecycleSummary? = nil,
        audit: ToolCallAudit? = nil,
        startedAt: Date = Date(),
        endedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.title = title
        self.kind = kind
        self.executor = executor
        self.lifecycle = lifecycle
        self.rawInput = rawInput
        self.rawInputPartial = rawInputPartial
        self.rawOutput = rawOutput
        self.error = error
        self.totalDurationMs = totalDurationMs
        self.executionDurationMs = executionDurationMs
        self.command = command
        self.audit = audit
        self.startedAt = startedAt
        self.endedAt = endedAt
    }
}

/// Audit metadata produced by the project-wide `tool_caller` middleware
/// stack (`Sources/BurinCore/Resources/pipelines/lib/tools/middleware.harn`).
/// Mirrors the conventional shape from std/llm/tool_middleware so a
/// renderer can read the same field whether the audit came from
/// `with_required_reason` (model-supplied "why"), `with_summary`
/// (rendered fallback), or `with_consent` (host-side approval).
public struct ToolCallAudit: Sendable, Equatable {
    /// User-facing one-liner. ACP `title` / OpenAI `summary_text`.
    public var summary: String?
    /// ACP `kind` (`read|edit|delete|move|search|execute|think|fetch|other`).
    public var kind: String?
    /// `consent.decision` from `with_consent` (`approved|denied|auto`).
    public var consentDecision: String?
    /// Names of every middleware layer that ran for this call, in the
    /// order they fired. Useful for debugging missing-layer issues.
    public var layers: [String]

    public init(
        summary: String? = nil,
        kind: String? = nil,
        consentDecision: String? = nil,
        layers: [String] = []
    ) {
        self.summary = summary
        self.kind = kind
        self.consentDecision = consentDecision
        self.layers = layers
    }
}
