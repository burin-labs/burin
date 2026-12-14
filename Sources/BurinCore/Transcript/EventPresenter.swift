//
//  EventPresenter.swift
//  BurinCore
//
//  Pure aggregation/filter/merge rules over the canonical
//  `TranscriptEntry` stream. Mirrors the Rust TUI's render rules in
//  `crates/burin-tui/render/src/transcript.rs` one-to-one; the rules
//  are specified in `docs/event-presentation.md`.
//
//  Cross-platform: Foundation only. The presenter is consumed by both
//  BurinApp's Agent sidebar and any future cross-platform headless
//  consumer; it must not import AppKit / SwiftUI / Combine.
//

import Foundation

public enum EventPresenter {

    // MARK: - Family classification

    public enum Family: String, Sendable, Equatable {
        case agentLifecycle
        case webSearch
        case webFetch
        case mcp
        case lsp
        case search
        case lookup
        case subagent
        case `default`
    }

    public static func family(for call: ToolCallEntry) -> Family {
        if agentLifecycleKind(for: call.name) != nil {
            return .agentLifecycle
        }
        if call.name == "web_search" {
            return .webSearch
        }
        if call.name == "web_fetch" || call.name == "fetch" {
            return .webFetch
        }
        if mcpServer(for: call.executor) != nil {
            return .mcp
        }
        if call.name.hasPrefix("lsp_") {
            return .lsp
        }
        if call.name == "tool_search" || call.name == "lookup" || call.name == "discover_tools" {
            return .lookup
        }
        if call.name == "subagent" {
            return .subagent
        }
        switch call.kind {
        case .some(.fetch): return .webFetch
        case .some(.search): return .search
        default: return .default
        }
    }

    // MARK: - Status

    public enum Status: String, Sendable, Equatable {
        case running
        case completed
        case failed
        case stopped
    }

    public static func status(for call: ToolCallEntry) -> Status {
        switch call.lifecycle {
        case .completed: return .completed
        case .failed: return .failed
        case .stopped: return .stopped
        default: return .running
        }
    }

    public static func worst(_ a: Status, _ b: Status) -> Status {
        let rank: [Status: Int] = [.failed: 4, .running: 3, .stopped: 2, .completed: 1]
        return (rank[a] ?? 0) >= (rank[b] ?? 0) ? a : b
    }

    // MARK: - Rows

    public enum Row: Sendable, Equatable {
        case single(SingleRow)
        case group(GroupRow)
    }

    public struct SingleRow: Sendable, Equatable {
        public var call: ToolCallEntry
        /// Trailing fragment merged from an adjacent diagnostics call.
        public var diagnostics: String?
        /// When this row is the recovery of an earlier failed call on
        /// the same target, the failing call is attached so the renderer
        /// can emit a multi-fragment line.
        public var recoveredFrom: ToolCallEntry?
    }

    public struct GroupRow: Sendable, Equatable {
        public var family: Family
        /// Server name when family is `.mcp`.
        public var mcpServer: String?
        public var count: Int
        public var totalDurationMs: UInt64
        public var status: Status
        public var samples: [String]
        public var calls: [ToolCallEntry]
    }

    public struct Options: Sendable, Equatable {
        public var debugMode: Bool
        public init(debugMode: Bool) { self.debugMode = debugMode }
    }

    /// Walk a turn's tool calls in arrival order and produce the
    /// presentation row sequence. Pure — no I/O.
    ///
    /// Calls with `lifecycle == .parseAborted` are dropped so the
    /// presenter matches the existing TUI semantics (the store deletes
    /// those entries on completion).
    public static func presentTurn(
        _ calls: [ToolCallEntry],
        options: Options
    ) -> [Row] {
        let filtered = calls.filter { $0.lifecycle != .parseAborted }
        var rows: [Row] = []
        var i = 0
        while i < filtered.count {
            let call = filtered[i]
            let fam = family(for: call)

            if fam != .default && fam != .subagent && fam != .agentLifecycle {
                let executor = call.executor
                var streak: [ToolCallEntry] = [call]
                var j = i + 1
                while j < filtered.count {
                    let next = filtered[j]
                    if family(for: next) == fam
                        && executorsMatch(executor, next.executor) {
                        streak.append(next)
                        j += 1
                    } else {
                        break
                    }
                }
                if streak.count >= 2 {
                    rows.append(.group(makeGroupRow(family: fam, calls: streak)))
                    i = j
                    continue
                }
            }

            if call.lifecycle == .failed {
                if let recoveryIdx = findRecoveryIndex(in: filtered, failedIndex: i) {
                    let recovery = filtered[recoveryIdx]
                    rows.append(.single(SingleRow(call: recovery, recoveredFrom: call)))
                    i = recoveryIdx + 1
                    continue
                }
            }

            let isEdit = call.kind == .edit || editLikeNames.contains(call.name)
            if isEdit, call.lifecycle == .completed {
                let diag = collectDiagnostics(in: filtered, editIndex: i)
                if let text = diag.text {
                    rows.append(
                        .single(SingleRow(call: call, diagnostics: text))
                    )
                    i = diag.consumedThrough + 1
                    continue
                }
            }

            rows.append(.single(SingleRow(call: call)))
            i += 1
        }
        return rows
    }

    // MARK: - Agent event filter

    public struct PresentableAgentEvent: Sendable, Equatable {
        public var kind: String
        public var verdict: String?
        public var category: String?
        public init(kind: String, verdict: String? = nil, category: String? = nil) {
            self.kind = kind
            self.verdict = verdict
            self.category = category
        }
    }

    public static func shouldPresent(
        agentEvent event: PresentableAgentEvent,
        debugMode: Bool
    ) -> Bool {
        if debugMode { return true }
        switch event.kind {
        case "judge_decision":
            return event.verdict != "continue"
        // The judge's opening half explains waiting, which the live review
        // surface already shows. In the durable transcript it would announce
        // every judge call, including the ones whose verdict is suppressed
        // just below.
        case "judge_started",
             "typed_checkpoint",
             "tool_call_audit",
             "compass_routing_decision",
             "control_outcome",
             "input_guardrail_verdict",
             "loop_control_decision",
             "scope_classifier_verdict",
             "iteration_start",
             "iteration_end":
            return false
        case "log":
            return event.category != "internal" && event.category != "phase"
        default:
            return true
        }
    }

    // MARK: - Group label helpers

    public static func groupLabel(for row: GroupRow) -> String {
        switch row.family {
        case .agentLifecycle: return "agent lifecycle, \(row.count) events"
        case .webSearch: return "Searched the web \(row.count)×"
        case .webFetch: return "Fetched \(row.count) pages"
        case .mcp: return "\(row.mcpServer ?? "mcp"), \(row.count) calls"
        case .lsp: return "lsp, \(row.count) lookups"
        case .search: return "\(row.count) searches"
        case .lookup: return "\(row.count) lookups"
        default: return "\(row.count) calls"
        }
    }

    /// Public helper used by IDE/TUI renderers that want a typed group
    /// row for a specific call streak (e.g. when SwiftUI already
    /// receives a same-kind run and needs to enrich it with
    /// EventPresenter's family-aware label + samples).
    public static func makeGroupRow(
        family: Family,
        calls: [ToolCallEntry]
    ) -> GroupRow {
        var aggregateStatus: Status = .completed
        var totalDurationMs: UInt64 = 0
        for call in calls {
            aggregateStatus = worst(aggregateStatus, status(for: call))
            totalDurationMs += call.totalDurationMs ?? 0
        }
        var mcpServer: String?
        if family == .mcp {
            mcpServer = self.mcpServer(for: calls.first?.executor)
        }
        let samples = collectSamples(family: family, calls: calls)
        return GroupRow(
            family: family,
            mcpServer: mcpServer,
            count: calls.count,
            totalDurationMs: totalDurationMs,
            status: aggregateStatus,
            samples: samples,
            calls: calls
        )
    }

    public static func groupIcon(for row: GroupRow) -> String {
        switch row.family {
        case .agentLifecycle: return "⏸"
        case .webSearch: return "🔎"
        case .webFetch: return "🌐"
        case .mcp: return "🔌"
        case .lsp: return "🎯"
        case .search: return "🔍"
        case .lookup: return "📚"
        case .subagent: return "↳"
        default: return "•"
        }
    }

    // MARK: - Agent lifecycle tool presentation

    public enum AgentLifecycleTool: String, Sendable, Equatable {
        case subagentPause = "subagent_pause"
        case subagentResume = "subagent_resume"
        case agentAwaitResumption = "agent_await_resumption"
    }

    public enum AgentLifecycleAccent: String, Sendable, Equatable {
        case pause
        case resume
        case await
    }

    public struct AgentLifecyclePresentation: Sendable, Equatable {
        public var tool: AgentLifecycleTool
        public var symbolName: String
        public var accent: AgentLifecycleAccent
        public var headline: String
        public var detail: String?
        public var inputPreview: String?
        public var inputFullText: String?
        public var accessibilityLabel: String

        public init(
            tool: AgentLifecycleTool,
            symbolName: String,
            accent: AgentLifecycleAccent,
            headline: String,
            detail: String? = nil,
            inputPreview: String? = nil,
            inputFullText: String? = nil,
            accessibilityLabel: String
        ) {
            self.tool = tool
            self.symbolName = symbolName
            self.accent = accent
            self.headline = headline
            self.detail = detail
            self.inputPreview = inputPreview
            self.inputFullText = inputFullText
            self.accessibilityLabel = accessibilityLabel
        }
    }

    public static func agentLifecycleKind(for name: String) -> AgentLifecycleTool? {
        AgentLifecycleTool(rawValue: name)
    }

    public static func agentLifecyclePresentation(for call: ToolCallEntry) -> AgentLifecyclePresentation? {
        guard let tool = agentLifecycleKind(for: call.name) else { return nil }
        switch tool {
        case .subagentPause:
            return pausePresentation(for: call)
        case .subagentResume:
            return resumePresentation(for: call)
        case .agentAwaitResumption:
            return awaitResumptionPresentation(for: call)
        }
    }

    // MARK: - Channel & drain transcript presentation (B-07, B-08)

    /// Single line summary the IDE inspector + TUI `/channels` rows
    /// render for a channel emit. Pure — no I/O.
    public static func channelEmitHeadline(_ entry: ChannelEmitEntry) -> String {
        let scope = scopeLabel(entry.scope, scopeId: entry.scopeId)
        let actor = trimmedNonEmpty(entry.emittedBy) ?? "agent"
        let base = "\(actor) emitted \(entry.nameResolved)"
        return scope.map { "\($0), \(base)" } ?? base
    }

    /// One-line preview of a channel emit's payload. Drops to the
    /// payload hash short prefix when nothing useful can be summarized.
    public static func channelEmitPayloadPreview(
        _ entry: ChannelEmitEntry,
        maxLength: Int = 80
    ) -> String? {
        if let summary = compactLifecycleValue(entry.payload, maxLength: maxLength) {
            return summary
        }
        let prefix = entry.payloadHash.split(separator: ":").last.map(String.init) ?? entry.payloadHash
        guard !prefix.isEmpty else { return nil }
        return "payload hash \(String(prefix.prefix(12)))"
    }

    public static func channelMatchHeadline(_ entry: ChannelMatchEntry) -> String {
        let scope = scopeLabel(entry.scope, scopeId: entry.scopeId)
        let trigger = trimmedNonEmpty(entry.triggerId) ?? entry.handlerKind
        let base = "\(trigger) matched \(entry.nameResolved)"
        return scope.map { "\($0), \(base)" } ?? base
    }

    /// "Batch 2/3 · window 47m" when the match is part of a batched
    /// dispatch; `nil` for fan-out-1 deliveries.
    public static func channelMatchBatchLabel(_ entry: ChannelMatchEntry) -> String? {
        let observed = entry.batchEventIds.count
        let size = max(entry.batchSize ?? 0, observed)
        guard size > 0 else { return nil }
        var parts: [String] = [
            observed > 0 && observed != size ? "Batch \(observed)/\(size)" : "Batch \(size)"
        ]
        if let window = entry.batchWindowMs {
            parts.append("window \(formatBatchWindow(milliseconds: window))")
        }
        if let key = trimmedNonEmpty(entry.batchKey) {
            parts.append("key \(key)")
        }
        if observed > 0 {
            let eventIds = entry.batchEventIds.map { String($0.prefix(8)) }.joined(separator: ",")
            parts.append("events \(eventIds)")
        }
        return parts.metadataJoined()
    }

    /// Headline for the drain decision card. `{itemSummary}` is the
    /// caller-facing identifier; we lead with the action so the
    /// timeline reads as a verb log.
    public static func drainDecisionHeadline(_ entry: DrainDecisionEntry) -> String {
        let action = drainActionVerb(entry.action)
        let item = trimmedNonEmpty(entry.itemSummary) ?? entry.itemId
        return "\(action), \(item)"
    }

    public static func drainDecisionDetail(_ entry: DrainDecisionEntry) -> String? {
        let category = drainCategoryLabel(entry.itemCategory)
        let reason = trimmedNonEmpty(entry.reason)
        switch (category, reason) {
        case let (cat?, reason?):
            return "\(cat), \(reason)"
        case let (cat?, nil):
            return cat
        case let (nil, reason?):
            return reason
        default:
            return nil
        }
    }

    /// Accent colour family used by the IDE cards. Renderers map this
    /// to whatever palette they prefer (the Swift card uses
    /// `Color.blue`/`Color.purple`/...).
    public enum ChannelAccent: String, Sendable, Equatable {
        case emit
        case match
    }

    public enum DrainAccent: String, Sendable, Equatable {
        case resume
        case cancel
        case deferred
        case wait
        case drain
        case acknowledge
        case finalize
        case handoff
    }

    public static func drainAccent(for action: DrainDecisionEntry.Action) -> DrainAccent {
        switch action {
        case .resume: return .resume
        case .cancel: return .cancel
        case .deferItem: return .deferred
        case .wait: return .wait
        case .drain: return .drain
        case .acknowledge: return .acknowledge
        case .finalize: return .finalize
        case .handoff: return .handoff
        }
    }

    private static func drainActionVerb(_ action: DrainDecisionEntry.Action) -> String {
        switch action {
        case .resume: return "Resume"
        case .cancel: return "Cancel"
        case .handoff: return "Hand off"
        case .acknowledge: return "Acknowledge"
        case .deferItem: return "Defer"
        case .wait: return "Wait"
        case .drain: return "Drain"
        case .finalize: return "Finalize"
        }
    }

    private static func drainCategoryLabel(_ category: DrainDecisionEntry.ItemCategory) -> String? {
        switch category {
        case .suspendedSubagent: return "suspended subagent"
        case .queuedTrigger: return "queued trigger"
        case .partialHandoff: return "partial handoff"
        case .inFlightLlmCall: return "in-flight LLM call"
        case .poolPendingTask: return "pool pending task"
        }
    }

    private static func scopeLabel(_ scope: String, scopeId: String) -> String? {
        let scope = trimmedNonEmpty(scope)
        let id = trimmedNonEmpty(scopeId)
        switch (scope, id) {
        case let (scope?, id?):
            return "\(scope) \(id)"
        case let (scope?, nil):
            return scope
        default:
            return nil
        }
    }

    /// Compact "47m", "12s", "2h" rendering — same vocabulary as the
    /// SubagentSuspension age stamp so users see one mental model
    /// across panels.
    private static func formatBatchWindow(milliseconds: Int) -> String {
        let seconds = max(0, milliseconds) / 1_000
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 48 { return "\(hours)h" }
        let days = hours / 24
        return "\(days)d"
    }
}

// MARK: - Internals

extension EventPresenter {
    static let editLikeNames: Set<String> = [
        "edit",
        "edit_file",
        "write",
        "write_file",
        "patch_file",
        "search_replace",
        "apply_structured_edit",
        "replace_symbol"
    ]

    static let diagnosticBearingNames: Set<String> = [
        "lsp_diagnostics",
        "inspect_test_results",
        "diagnostics"
    ]

    static let lifecycleHandleKeys = [
        "handle",
        "handle_id",
        "handleId",
        "worker",
        "worker_id",
        "workerId"
    ]

    static let webSearchStopwords: Set<String> = [
        "the", "a", "an", "of", "for", "to", "in", "on", "with", "and", "or",
        "is", "are", "was", "were", "how", "what", "why", "when", "do", "does"
    ]

    static func mcpServer(for executor: ACPToolExecutor?) -> String? {
        guard let executor else { return nil }
        switch executor {
        case .mcpServer(let name): return name
        default: return nil
        }
    }

    static func executorsMatch(_ a: ACPToolExecutor?, _ b: ACPToolExecutor?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case (.some(let x), .some(let y)): return x == y
        default: return false
        }
    }

    static func collectSamples(family: Family, calls: [ToolCallEntry]) -> [String] {
        var seen = Set<String>()
        var samples: [String] = []

        func pushUnique(_ s: String) {
            let trimmed = s.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !seen.contains(trimmed) else { return }
            seen.insert(trimmed)
            samples.append(trimmed)
        }

        for call in calls {
            if samples.count >= 3 { break }
            switch family {
            case .webSearch:
                if let q = stringArg(call.rawInput, "query") {
                    pushUnique(summarizeKeywords(q))
                }
            case .webFetch:
                if let url = stringArg(call.rawInput, "url") {
                    pushUnique(ellipsizeUrl(url))
                }
            case .mcp:
                pushUnique(call.title ?? call.name)
            case .lsp:
                if let path = stringArg(call.rawInput, "path") {
                    if let line = intArg(call.rawInput, "line") {
                        pushUnique("\(path):\(line + 1)")
                    } else {
                        pushUnique(path)
                    }
                }
            case .search:
                if let pat = stringArg(call.rawInput, "pattern")
                    ?? stringArg(call.rawInput, "query") {
                    pushUnique(pat)
                }
            case .lookup:
                if let q = stringArg(call.rawInput, "query")
                    ?? stringArg(call.rawInput, "pattern")
                    ?? stringArg(call.rawInput, "name") {
                    pushUnique(q)
                }
            default:
                break
            }
        }
        return samples
    }

    static func summarizeKeywords(_ query: String, maxTokens: Int = 3) -> String {
        var tokens: [String] = []
        let separators = CharacterSet(charactersIn: " \t\n,;:!?\"'()[]{}")
        for raw in query.components(separatedBy: separators) {
            let t = raw.trimmingCharacters(in: .whitespaces)
            if t.count < 3 { continue }
            if webSearchStopwords.contains(t.lowercased()) { continue }
            tokens.append(t)
            if tokens.count >= maxTokens { break }
        }
        if !tokens.isEmpty {
            return tokens.joined(separator: " ")
        }
        return String(query.prefix(60))
    }

    static func ellipsizeUrl(_ url: String, maxLength: Int = 50) -> String {
        guard let parsed = URL(string: url), let host = parsed.host else {
            return url.count > maxLength ? String(url.prefix(maxLength - 1)) + "…" : url
        }
        let segments = parsed.path.split(separator: "/").map(String.init)
        if segments.isEmpty {
            return host.count > maxLength ? String(host.prefix(maxLength - 1)) + "…" : host
        }
        let last = segments.last ?? ""
        let compact = segments.count > 1 ? "\(host)/…/\(last)" : "\(host)/\(last)"
        return compact.count > maxLength
            ? String(compact.prefix(maxLength - 1)) + "…"
            : compact
    }

    static func findRecoveryIndex(
        in calls: [ToolCallEntry],
        failedIndex: Int
    ) -> Int? {
        let failed = calls[failedIndex]
        guard let target = canonicalTarget(failed) else { return nil }
        let end = min(calls.count, failedIndex + 4)
        for k in (failedIndex + 1)..<end {
            let candidate = calls[k]
            if candidate.lifecycle != .completed { continue }
            if canonicalTarget(candidate) == target { return k }
        }
        return nil
    }

    static func canonicalTarget(_ call: ToolCallEntry) -> String? {
        switch call.kind {
        case .some(let kind) where kind == .read || kind == .edit || kind == .delete:
            guard let path = stringArg(call.rawInput, "path")
                ?? stringArg(call.rawInput, "file") else { return nil }
            return "\(kind.rawValue):\(path)"
        case .some(.search):
            guard let pat = stringArg(call.rawInput, "pattern")
                ?? stringArg(call.rawInput, "query") else { return nil }
            return "search:\(pat)"
        case .some(.fetch):
            guard let url = stringArg(call.rawInput, "url") else { return nil }
            return "fetch:\(url)"
        default:
            return nil
        }
    }

    struct DiagnosticMatch {
        let text: String?
        let consumedThrough: Int
    }

    static func collectDiagnostics(
        in calls: [ToolCallEntry],
        editIndex: Int
    ) -> DiagnosticMatch {
        let editCall = calls[editIndex]
        let editedPath = stringArg(editCall.rawInput, "path")
            ?? stringArg(editCall.rawInput, "file") ?? ""
        let end = min(calls.count, editIndex + 4)
        for k in (editIndex + 1)..<end {
            let candidate = calls[k]
            if !diagnosticBearingNames.contains(candidate.name) { continue }
            if candidate.lifecycle != .completed { continue }
            let candidatePath = stringArg(candidate.rawInput, "path")
                ?? stringArg(candidate.rawInput, "file") ?? ""
            if !editedPath.isEmpty, !candidatePath.isEmpty, candidatePath != editedPath {
                continue
            }
            if let counts = readDiagnosticCounts(candidate.rawOutput) {
                return DiagnosticMatch(text: formatCounts(counts), consumedThrough: k)
            }
        }
        return DiagnosticMatch(text: nil, consumedThrough: editIndex)
    }

    struct DiagnosticCounts: Equatable {
        var warnings: Int
        var errors: Int
    }

    static func readDiagnosticCounts(_ raw: ACPValue?) -> DiagnosticCounts? {
        guard let raw, let obj = raw.objectValue else { return nil }
        let warnings = intArg(.object(obj), "warnings")
            ?? intArg(.object(obj), "warning_count")
            ?? 0
        let errors = intArg(.object(obj), "errors")
            ?? intArg(.object(obj), "error_count")
            ?? 0
        if warnings == 0 && errors == 0 {
            if let arr = obj["diagnostics"]?.arrayValue {
                var w = 0
                var e = 0
                for item in arr {
                    if case .object(let dict) = item,
                       let sev = dict["severity"]?.stringValue {
                        if sev == "error" {
                            e += 1
                        } else if sev == "warning" {
                            w += 1
                        }
                    }
                }
                if w == 0 && e == 0 { return nil }
                return DiagnosticCounts(warnings: w, errors: e)
            }
            return nil
        }
        return DiagnosticCounts(warnings: warnings, errors: errors)
    }

    static func formatCounts(_ counts: DiagnosticCounts) -> String {
        var parts: [String] = []
        if counts.warnings > 0 {
            parts.append(counts.warnings == 1 ? "1 warning" : "\(counts.warnings) warnings")
        }
        if counts.errors > 0 {
            parts.append(counts.errors == 1 ? "1 error" : "\(counts.errors) errors")
        }
        return parts.joined(separator: ", ")
    }

    static func stringArg(_ value: ACPValue?, _ key: String) -> String? {
        guard let value, let obj = value.objectValue else { return nil }
        return obj[key]?.stringValue
    }

    static func intArg(_ value: ACPValue?, _ key: String) -> Int? {
        guard let value, let obj = value.objectValue else { return nil }
        return obj[key]?.intValue
    }

    static func pausePresentation(for call: ToolCallEntry) -> AgentLifecyclePresentation {
        let handle = firstLifecycleString(call.rawInput, keys: lifecycleHandleKeys, position: 0)
        let short = shortLifecycleID(handle)
        let reason = lifecycleString(call.rawInput, key: "reason", position: 1)
        let headline = appendOptionalSuffix("↳ Parent paused child \(short)", separator: ": ", suffix: reason)
        let accessibility = appendOptionalSuffix(
            "Parent paused child \(short)",
            separator: ": ",
            suffix: reason
        )
        return AgentLifecyclePresentation(
            tool: .subagentPause,
            symbolName: "pause.circle.fill",
            accent: .pause,
            headline: headline,
            accessibilityLabel: accessibility
        )
    }

    static func resumePresentation(for call: ToolCallEntry) -> AgentLifecyclePresentation {
        let handle = firstLifecycleString(call.rawInput, keys: lifecycleHandleKeys, position: 0)
        let short = shortLifecycleID(handle)
        let input = lifecycleValue(call.rawInput, key: "input", position: 1)
        let inputPreview = compactLifecycleValue(input, maxLength: 80).map { "input: \($0)" }
        let inputFullText = compactLifecycleValue(input, maxLength: 240)
        let continueTranscript = lifecycleValue(call.rawInput, key: "continue_transcript", position: 2)?.boolValue
        let transcriptDetail = continueTranscript == false ? "starts from resume input" : nil
        var accessibilityPieces = ["Parent resumed child \(short)"]
        if let inputPreview { accessibilityPieces.append(inputPreview) }
        if let transcriptDetail { accessibilityPieces.append(transcriptDetail) }
        return AgentLifecyclePresentation(
            tool: .subagentResume,
            symbolName: "play.circle.fill",
            accent: .resume,
            headline: "↳ Parent resumed child \(short)",
            detail: transcriptDetail,
            inputPreview: inputPreview,
            inputFullText: inputFullText,
            accessibilityLabel: accessibilityPieces.joined(separator: ", ")
        )
    }

    static func awaitResumptionPresentation(for call: ToolCallEntry) -> AgentLifecyclePresentation {
        let reason = lifecycleString(call.rawInput, key: "reason", position: 0)
        let conditions = lifecycleValue(call.rawInput, key: "conditions", position: 1)
        let conditionsText = lifecycleConditionsSummary(conditions)
        let headline = appendOptionalSuffix("⏸ Agent self-parked", separator: ": ", suffix: reason)
        let accessibility = appendOptionalSuffix(
            "Agent self-parked",
            separator: ": ",
            suffix: reason
        )
        return AgentLifecyclePresentation(
            tool: .agentAwaitResumption,
            symbolName: "pause.fill",
            accent: .await,
            headline: headline,
            detail: conditionsText,
            accessibilityLabel: [accessibility, conditionsText].compactMap { $0 }.joined(separator: ", ")
        )
    }

    static func appendOptionalSuffix(_ base: String, separator: String, suffix: String?) -> String {
        guard let suffix, !suffix.isEmpty else { return base }
        return "\(base)\(separator)\(suffix)"
    }

    static func shortLifecycleID(_ value: String?) -> String {
        guard let value = trimmedNonEmpty(value) else { return "unknown" }
        return String(value.prefix(8))
    }

    static func firstLifecycleString(_ value: ACPValue?, keys: [String], position: Int) -> String? {
        if let obj = value?.objectValue {
            for key in keys {
                if let match = trimmedNonEmpty(obj[key]?.stringValue) {
                    return match
                }
            }
        }
        let raw = lifecycleValue(value, key: keys.first ?? "", position: position)?.stringValue
        return trimmedNonEmpty(raw)
    }

    static func lifecycleString(_ value: ACPValue?, key: String, position: Int) -> String? {
        let raw = lifecycleValue(value, key: key, position: position)?.stringValue
        return trimmedNonEmpty(raw)
    }

    static func lifecycleValue(_ value: ACPValue?, key: String, position: Int) -> ACPValue? {
        guard let value else { return nil }
        if let obj = value.objectValue {
            return obj[key]
        }
        if let array = value.arrayValue, array.indices.contains(position) {
            return array[position]
        }
        return position == 0 ? value : nil
    }

    public static func lifecycleConditionsSummary(_ value: ACPValue?) -> String? {
        guard let value else { return nil }
        if let obj = value.objectValue {
            var parts: [String] = []
            if let event = trimmedNonEmpty(obj["on_event"]?.stringValue) {
                parts.append("event \(event)")
            }
            if let timeout = timeoutConditionSummary(obj["timeout"]) {
                parts.append(timeout)
            }
            if let trigger = triggerConditionSummary(obj["trigger"]) {
                parts.append(trigger)
            }
            let known = Set(["on_event", "timeout", "trigger"])
            for key in obj.keys.sorted() where !known.contains(key) {
                parts.append(key)
            }
            return parts.isEmpty ? nil : "conditions: \(parts.joined(separator: ", "))"
        }
        return compactLifecycleValue(value, maxLength: 80).map { "conditions: \($0)" }
    }

    static func triggerConditionSummary(_ value: ACPValue?) -> String? {
        guard let value else { return nil }
        if let obj = value.objectValue {
            let provider = trimmedNonEmpty(obj["provider"]?.stringValue)
            let kind = trimmedNonEmpty(obj["kind"]?.stringValue)
                ?? trimmedNonEmpty(obj["event"]?.stringValue)
            let number = obj["number"]?.intValue
                ?? obj["pull_request"]?.objectValue?["number"]?.intValue
                ?? obj["pullRequest"]?.objectValue?["number"]?.intValue
            var target = [provider, kind].compactMap { $0 }.joined(separator: " ")
            if let number {
                target = target.isEmpty ? "#\(number)" : "\(target) #\(number)"
            }
            if !target.isEmpty {
                return "waiting on \(target)"
            }
        }
        return compactLifecycleValue(value, maxLength: 48).map { "trigger \($0)" }
    }

    static func timeoutConditionSummary(_ value: ACPValue?) -> String? {
        guard let value else { return nil }
        if let obj = value.objectValue {
            let duration = obj["duration_minutes"]?.intValue
                .map { "\($0)m" }
                ?? compactLifecycleValue(obj["duration"], maxLength: 24)
                ?? "configured"
            let action = trimmedNonEmpty(obj["on_timeout"]?.stringValue)
            return appendOptionalSuffix("timeout \(duration)", separator: " → ", suffix: action)
        }
        return compactLifecycleValue(value, maxLength: 48).map { "timeout \($0)" }
    }

    static func compactLifecycleValue(_ value: ACPValue?, maxLength: Int) -> String? {
        guard let value else { return nil }
        if case .null = value { return nil }
        let raw = value.stringValue ?? value.displayString
        let compact = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !compact.isEmpty else { return nil }
        return compact.count > maxLength
            ? String(compact.prefix(maxLength - 1)) + "…"
            : compact
    }

    static func trimmedNonEmpty(_ value: String?) -> String? {
        value.trimmedNonEmpty
    }
}
