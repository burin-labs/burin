import Foundation
import SwiftUI
import BurinCore

struct PipelineTraceStatusPill: Identifiable {
    var id: String { label }
    let label: String
    let tint: Color
}

struct PipelineTraceEventGroup: Identifiable {
    var id: UUID { events.first?.id ?? UUID() }
    let events: [PipelineTrace.SpanEvent]

    var kind: PipelineTrace.SpanKind? { events.first?.kind }
    var isLLMGroup: Bool { events.count > 1 && kind == .llm }
    var isHostCallGroup: Bool { events.count > 1 && kind == .hostCall }
}

enum PipelineTracePresentation {
    /// One projection per SwiftUI update. A trace can contain hundreds of spans,
    /// so scanning and sorting the transcript for each header/detail field made
    /// opening the card repeat the same work several times on the main actor.
    /// Detail groups are assembled only while the card is expanded.
    struct Snapshot {
        let events: [PipelineTrace.SpanEvent]
        let groups: [PipelineTraceEventGroup]
        let headerSummary: String
        let statusPills: [PipelineTraceStatusPill]
        let totalDuration: TimeInterval
        let hasReportableContent: Bool

        init(trace: PipelineTrace, transcriptStore: TranscriptStore?, includeDetails: Bool) {
            let events = PipelineTracePresentation.events(from: trace, transcriptStore: transcriptStore)
            self.events = events
            self.groups = includeDetails ? PipelineTracePresentation.makeEventGroups(events) : []
            self.headerSummary = PipelineTracePresentation.headerSummary(
                events: events,
                workerUpdateCount: trace.workerUpdates.count
            )
            self.statusPills = includeDetails ? PipelineTracePresentation.statusPills(events: events) : []
            self.totalDuration = PipelineTracePresentation.totalDuration(events: events, fallback: trace.totalDuration)
            self.hasReportableContent = PipelineTracePresentation.hasReportableContent(for: trace, events: events)
        }
    }

    static func groupedEvents(from trace: PipelineTrace) -> [PipelineTraceEventGroup] {
        makeEventGroups(trace.steps.flatMap(\.events))
    }

    static func groupedEvents(from trace: PipelineTrace, transcriptStore: TranscriptStore?) -> [PipelineTraceEventGroup] {
        makeEventGroups(events(from: trace, transcriptStore: transcriptStore))
    }

    static func events(from trace: PipelineTrace, transcriptStore: TranscriptStore?) -> [PipelineTrace.SpanEvent] {
        let toolEvents = transcriptStore?.entries.compactMap { entry -> PipelineTrace.SpanEvent? in
            guard case .toolCall(let toolCall) = entry else { return nil }
            if let traceStart = trace.steps.first?.startTime,
               toolCall.startedAt < traceStart {
                return nil
            }
            return spanEvent(from: toolCall)
        } ?? []
        guard !toolEvents.isEmpty else {
            return trace.steps.flatMap(\.events)
        }

        let transcriptToolCallIDs = Set(toolEvents.map(\.callId))
        let traceEvents = trace.steps
            .flatMap(\.events)
            .filter { !($0.kind == .tool && transcriptToolCallIDs.contains($0.callId)) }
        return (traceEvents + toolEvents).sorted { lhs, rhs in
            if lhs.startTime == rhs.startTime {
                return lhs.callId < rhs.callId
            }
            return lhs.startTime < rhs.startTime
        }
    }

    /// Whether a span tells the reader anything beyond its own existence.
    ///
    /// A span with no duration, no tokens, no model, no error and no streamed
    /// text is scaffolding: the card renders its label and a `0ms` timer and
    /// says nothing about what the agent did.
    static func carriesInformation(_ event: PipelineTrace.SpanEvent) -> Bool {
        if event.durationMs != nil { return true }
        if (event.inputTokens ?? 0) > 0 { return true }
        if (event.outputTokens ?? 0) > 0 { return true }
        if event.streamingTokens > 0 { return true }
        if !event.streamingText.isEmpty { return true }
        if event.model?.isEmpty == false { return true }
        if event.isError { return true }
        if metadataString(event, key: "error")?.isEmpty == false { return true }
        if metadataString(event, key: "error_category")?.isEmpty == false { return true }
        return false
    }

    /// Whether the "How the agent worked" card has anything worth opening.
    ///
    /// The card used to appear whenever *any* trace object existed — a bare
    /// `runRecord` was enough, so a card could render with zero spans, a `0ms`
    /// header and "No activity yet" as its entire contents. A run-log path is a
    /// debug affordance, not something the card can tell the reader about the
    /// turn, so it no longer counts on its own.
    /// Slowest step that actually took time. A 0ms phantom on a dead run is
    /// not a measurement — suppress it rather than calling the run fast.
    static func slowestReportableStep(
        in events: [PipelineTrace.SpanEvent]
    ) -> PipelineTrace.SpanEvent? {
        events.compactMap { event -> (PipelineTrace.SpanEvent, Int)? in
            guard let duration = event.durationMs, duration > 0 else { return nil }
            return (event, duration)
        }.max(by: { $0.1 < $1.1 })?.0
    }

    static func hasReportableContent(
        for trace: PipelineTrace,
        transcriptStore: TranscriptStore?
    ) -> Bool {
        hasReportableContent(for: trace, events: events(from: trace, transcriptStore: transcriptStore))
    }

    private static func hasReportableContent(
        for trace: PipelineTrace,
        events: [PipelineTrace.SpanEvent]
    ) -> Bool {
        if !trace.warnings.isEmpty { return true }
        if !trace.workerUpdates.isEmpty { return true }
        if trace.contextReadiness != nil { return true }
        return events.contains(where: carriesInformation)
    }

    static func headerSummary(for trace: PipelineTrace) -> String {
        headerSummary(events: trace.steps.flatMap(\.events), workerUpdateCount: trace.workerUpdates.count)
    }

    static func headerSummary(for trace: PipelineTrace, transcriptStore: TranscriptStore?) -> String {
        headerSummary(
            events: events(from: trace, transcriptStore: transcriptStore),
            workerUpdateCount: trace.workerUpdates.count
        )
    }

    static func statusPills(for trace: PipelineTrace) -> [PipelineTraceStatusPill] {
        statusPills(events: trace.steps.flatMap(\.events))
    }

    static func statusPills(for trace: PipelineTrace, transcriptStore: TranscriptStore?) -> [PipelineTraceStatusPill] {
        statusPills(events: events(from: trace, transcriptStore: transcriptStore))
    }

    static func totalDuration(for trace: PipelineTrace, transcriptStore: TranscriptStore?) -> TimeInterval {
        totalDuration(
            events: events(from: trace, transcriptStore: transcriptStore),
            fallback: trace.totalDuration
        )
    }

    private static func totalDuration(events: [PipelineTrace.SpanEvent], fallback: TimeInterval) -> TimeInterval {
        let eventBounds = events.map { event in
            (
                start: event.startTime,
                end: event.endTime
                    ?? event.duration.map { event.startTime.addingTimeInterval($0) }
                    ?? (event.status == .running ? Date() : event.startTime)
            )
        }
        guard let firstStart = eventBounds.map(\.start).min(),
              let lastEnd = eventBounds.map(\.end).max()
        else {
            return fallback
        }
        return max(0, lastEnd.timeIntervalSince(firstStart))
    }

    private static func headerSummary(events: [PipelineTrace.SpanEvent], workerUpdateCount: Int) -> String {
        var parts: [String] = []
        let toolCount = events.filter { $0.kind == .tool }.count
        let llmCount = events.filter { $0.kind == .llm }.count
        let commandCount = events.filter {
            normalizedSpanLabel($0) == "Run command"
        }.count
        let backgroundCount = events.filter { $0.kind == .hostCall }.count - commandCount

        if toolCount > 0 {
            parts.append("\(toolCount) tool \(toolCount == 1 ? "action" : "actions")")
        }
        if commandCount > 0 {
            parts.append("\(commandCount) command\(commandCount == 1 ? "" : "s")")
        }
        if backgroundCount > 0 {
            parts.append("\(backgroundCount) background \(backgroundCount == 1 ? "step" : "steps")")
        }
        if llmCount > 0 {
            parts.append("\(llmCount) model \(llmCount == 1 ? "turn" : "turns")")
        }
        if workerUpdateCount > 0 {
            parts.append("\(workerUpdateCount) helper \(workerUpdateCount == 1 ? "task" : "tasks")")
        }
        if parts.isEmpty {
            return "The agent is still building its work plan"
        }
        return parts.metadataJoined()
    }

    private static func statusPills(events: [PipelineTrace.SpanEvent]) -> [PipelineTraceStatusPill] {
        let fileReads = events.filter { normalizedSpanToolName($0) == "read" }.count
        let searches = events.filter { normalizedSpanToolName($0) == "search" }.count
        let edits = events.filter { normalizedSpanToolName($0) == "edit" || normalizedSpanToolName($0) == "scaffold" }.count
        let commands = events.filter { normalizedSpanToolName($0) == "run" }.count

        var pills: [PipelineTraceStatusPill] = []
        if fileReads > 0 { pills.append(PipelineTraceStatusPill(label: "\(fileReads) files read", tint: BurinColors.info)) }
        if searches > 0 { pills.append(PipelineTraceStatusPill(label: "\(searches) searches", tint: .cyan)) }
        if edits > 0 { pills.append(PipelineTraceStatusPill(label: "\(edits) edits", tint: .orange)) }
        if commands > 0 { pills.append(PipelineTraceStatusPill(label: "\(commands) commands", tint: .green)) }
        return pills
    }

    static func hostCallSummary(for events: [PipelineTrace.SpanEvent]) -> String {
        let distinctNames = Array(Set(events.map(\.name))).sorted()
        if distinctNames.count == 1, let name = distinctNames.first {
            return "\(events.count) \(simplifiedSpanLabel(name).lowercased())"
        }
        return "\(events.count) background \(events.count == 1 ? "step" : "steps")"
    }

    static func makeEventGroups(_ events: [PipelineTrace.SpanEvent]) -> [PipelineTraceEventGroup] {
        var groups: [PipelineTraceEventGroup] = []
        var index = 0
        while index < events.count {
            if events[index].kind == .llm || events[index].kind == .hostCall {
                var end = index + 1
                while end < events.count && events[end].kind == events[index].kind {
                    end += 1
                }
                groups.append(PipelineTraceEventGroup(events: Array(events[index..<end])))
                index = end
            } else {
                groups.append(PipelineTraceEventGroup(events: [events[index]]))
                index += 1
            }
        }
        return groups
    }

    private static func spanEvent(from entry: ToolCallEntry) -> PipelineTrace.SpanEvent {
        var metadata: [String: Any] = [
            "tool_name": entry.name,
            "lifecycle": entry.lifecycle.rawValue
        ]
        if let title = entry.title {
            metadata["title"] = title
        }
        if let kind = entry.kind {
            metadata["classification"] = kind.rawValue
        }
        if let executor = entry.executor {
            metadata["executor"] = executorBadgeLabel(executor)
        }
        if let error = entry.error {
            metadata["error_category"] = error.category.displayLabel
            metadata["error"] = error.message
        }
        if let rawInput = entry.rawInput {
            metadata["raw_input"] = rawInput.displayString
        } else if let partial = entry.rawInputPartial {
            metadata["raw_input_partial"] = partial
        }
        if let rawOutput = entry.rawOutput {
            metadata["raw_output"] = rawOutput.displayString
        }
        if let executionDurationMs = entry.executionDurationMs {
            metadata["execution_duration_ms"] = clampedInt(executionDurationMs)
        }

        return PipelineTrace.SpanEvent(
            callId: entry.id,
            kind: .tool,
            name: entry.name,
            script: nil,
            metadata: metadata,
            startTime: entry.startedAt,
            endTime: entry.endedAt,
            status: stepStatus(for: entry.lifecycle),
            durationMs: entry.totalDurationMs.map(clampedInt),
            isError: entry.lifecycle == .failed || entry.lifecycle == .parseAborted
        )
    }

    private static func clampedInt(_ value: UInt64) -> Int {
        value > UInt64(Int.max) ? Int.max : Int(value)
    }

    private static func stepStatus(for lifecycle: ToolCallLifecycle) -> PipelineTrace.StepStatus {
        switch lifecycle {
        case .completed:
            return .succeeded
        case .failed, .parseAborted:
            return .failed
        case .stopped:
            return .stopped
        case .parsing, .pendingExecution, .executing:
            return .running
        }
    }
}

func spanIcon(_ kind: PipelineTrace.SpanKind) -> String {
    switch kind {
    case .llm: return "brain"
    case .tool: return "wrench"
    case .builtin: return "gearshape"
    case .hostCall: return "arrow.left.arrow.right"
    }
}

func spanLabel(_ event: PipelineTrace.SpanEvent) -> String {
    if event.kind == .llm {
        if let iteration = metadataInt(event, key: "iteration") {
            return "Model turn \(iteration + 1)"
        }
        return "LLM call"
    }
    if event.kind == .tool, let toolName = metadataString(event, key: "tool_name") {
        return simplifiedSpanLabel(toolName)
    }
    return simplifiedSpanLabel(event.name)
}

private func normalizedSpanToolName(_ event: PipelineTrace.SpanEvent) -> String {
    let rawName = metadataString(event, key: "tool_name") ?? event.name
    if event.kind == .tool {
        return ToolPresentation.canonicalName(rawName)
    }
    if event.kind == .hostCall, rawName.hasPrefix("host.") {
        let hostName = String(rawName.dropFirst("host.".count))
        return ToolPresentation.canonicalName(hostName)
    }
    return ToolPresentation.canonicalName(rawName)
}

private func normalizedSpanLabel(_ event: PipelineTrace.SpanEvent) -> String {
    let normalized = normalizedSpanToolName(event)
    return ToolPresentation.info(for: normalized).traceLabel ?? simplifiedSpanLabel(event.name)
}

func simplifiedSpanLabel(_ label: String) -> String {
    let canonical = ToolPresentation.canonicalName(label)
    let toolInfo = ToolPresentation.info(for: canonical)
    if toolInfo.traceLabel != nil,
       ToolPresentation.canonicalSurface.contains(canonical) {
        return toolInfo.traceLabel ?? toolInfo.displayLabel
    }
    switch label {
    case "llm_call":
        return "LLM call"
    case "agent_call":
        return "Agent call"
    case "list_directory":
        return "Inspect folder"
    case "write_file":
        return "Create file"
    case "delete_file":
        return "Delete file"
    case "host.runtime.pipeline_input":
        return "Prepare context"
    case "host.project.mcp_config":
        return "Load MCP configuration"
    default:
        return humanizeIdentifier(label)
    }
}

func spanColor(_ event: PipelineTrace.SpanEvent) -> Color {
    if event.isError { return .red }
    switch event.kind {
    case .llm: return BurinColors.reasoning
    case .tool: return BurinColors.info
    case .builtin: return .secondary
    case .hostCall: return .orange
    }
}

func durationColor(ms: Int, kind: PipelineTrace.SpanKind) -> Color {
    let (fast, slow) = kind == .llm ? (15000, 60000) : (2000, 10000)
    if ms < fast { return .green }
    if ms < slow { return .yellow }
    return .red
}

func extractThinkContent(_ text: String) -> (think: String, output: String) {
    var think = ""
    var output = ""
    var remaining = text
    while let start = remaining.range(of: "<think>") {
        output += remaining[..<start.lowerBound]
        remaining = String(remaining[start.upperBound...])
        if let end = remaining.range(of: "</think>") {
            think += remaining[..<end.lowerBound]
            remaining = String(remaining[end.upperBound...])
        } else {
            think += remaining
            remaining = ""
        }
    }
    output += remaining
    return (
        think.trimmingCharacters(in: .whitespacesAndNewlines),
        output.trimmingCharacters(in: .whitespacesAndNewlines)
    )
}

func formatDuration(_ seconds: TimeInterval) -> String {
    if seconds < 1 {
        return String(format: "%.0fms", seconds * 1000)
    }
    if seconds < 60 {
        return String(format: "%.1fs", seconds)
    }
    return ElapsedTime.compact(seconds: Int(seconds))
}

func formatCompactTokenCount(_ count: Int) -> String {
    if count >= 1000 {
        return String(format: "%.1fK", Double(count) / 1000.0)
    }
    return "\(count)"
}

func humanizeIdentifier(_ identifier: String) -> String {
    let knownAcronyms: [String: String] = [
        "llm": "LLM",
        "api": "API",
        "json": "JSON",
        "mcp": "MCP",
        "lsp": "LSP",
        "ui": "UI",
        "ide": "IDE",
        "cpu": "CPU",
        "gpu": "GPU",
        "url": "URL"
    ]

    return identifier
        .split(separator: "_")
        .map { rawPart in
            let lower = rawPart.lowercased()
            if let acronym = knownAcronyms[lower] {
                return acronym
            }
            return rawPart.prefix(1).uppercased() + rawPart.dropFirst().lowercased()
        }
        .joined(separator: " ")
}

func metadataString(_ event: PipelineTrace.SpanEvent, key: String) -> String? {
    event.metadata[key] as? String
}

func metadataInt(_ event: PipelineTrace.SpanEvent, key: String) -> Int? {
    if let value = event.metadata[key] as? Int { return value }
    if let value = event.metadata[key] as? Double { return Int(value) }
    return nil
}

func metadataStringArray(_ event: PipelineTrace.SpanEvent, key: String) -> [String]? {
    if let value = event.metadata[key] as? [String] { return value }
    if let value = event.metadata[key] as? [Any] {
        let strings = value.compactMap { $0 as? String }
        return strings.isEmpty ? nil : strings
    }
    return nil
}

/// One labelled fact about a span, as the trace panel's detail grid shows it.
struct TraceMetaRow: Hashable {
    let label: String
    let value: String
}

/// Everything the trace panel says about one span, derived from the span alone.
///
/// Pure data so the panel's vocabulary is testable without driving a view's
/// disclosure state. Deliberately no call-id row: `HarnAgentEventParams.traceCallId`
/// is `agent-loop:<session>:<iteration>`, and the 12-character elision this grid
/// used to apply cut it mid-session-id — the reported "agent-loop:u" — which
/// read as a mysterious internal name rather than an identifier. The one part of
/// it a reader can act on is the iteration, already spelled out as "Turn N".
func spanMetaRows(_ event: PipelineTrace.SpanEvent) -> [TraceMetaRow] {
    var rows: [TraceMetaRow] = []
    rows.append(TraceMetaRow(label: "Summary", value: spanNarrative(event)))
    if let model = event.model {
        rows.append(TraceMetaRow(label: "Model", value: model))
    }
    if let rule = metadataString(event, key: "inference_boundary_rule") {
        rows.append(TraceMetaRow(label: "Privacy rule", value: rule))
    }
    if let iteration = metadataInt(event, key: "iteration") {
        rows.append(TraceMetaRow(label: "Turn", value: "\(iteration + 1)"))
    }
    if let classification = metadataString(event, key: "classification") {
        rows.append(TraceMetaRow(label: "Effect", value: humanizeIdentifier(classification)))
    }
    if let executor = metadataString(event, key: "executor") {
        rows.append(TraceMetaRow(label: "Executor", value: executor))
    }
    if let lifecycle = metadataString(event, key: "lifecycle") {
        rows.append(TraceMetaRow(label: "Lifecycle", value: humanizeIdentifier(lifecycle)))
    }
    if let executionDurationMs = metadataInt(event, key: "execution_duration_ms") {
        rows.append(TraceMetaRow(
            label: "Execution",
            value: formatDuration(Double(executionDurationMs) / 1000.0)
        ))
    }
    if let input = event.inputTokens {
        rows.append(TraceMetaRow(label: "Context in", value: "\(formatCompactTokenCount(input)) tokens"))
    }
    if let output = event.outputTokens {
        rows.append(TraceMetaRow(label: "Response", value: "\(formatCompactTokenCount(output)) tokens"))
    } else if event.streamingTokens > 0 {
        rows.append(TraceMetaRow(label: "Streaming", value: "\(formatCompactTokenCount(event.streamingTokens)) tokens"))
    }
    if let errorCategory = metadataString(event, key: "error_category") {
        rows.append(TraceMetaRow(label: "Error", value: errorCategory))
    }
    rows.append(TraceMetaRow(label: "Status", value: event.status.rawValue.capitalized))
    return rows
}

func spanNarrative(_ event: PipelineTrace.SpanEvent) -> String {
    switch event.kind {
    case .llm:
        if let iteration = metadataInt(event, key: "iteration") {
            return "Turn \(iteration + 1) of the agent loop"
        }
        return "One model turn"
    case .tool:
        if let classification = metadataString(event, key: "classification") {
            return "\(humanizeIdentifier(classification)) tool action"
        }
        return "Tool execution"
    case .builtin:
        return "Builtin runtime work"
    case .hostCall:
        return "Host-side runtime work"
    }
}

func iterationSummary(_ events: [PipelineTrace.SpanEvent]) -> String? {
    let values = events.compactMap { metadataInt($0, key: "iteration") }.sorted()
    guard let first = values.first, let last = values.last else { return nil }
    if first == last {
        return "turn \(first + 1)"
    }
    return "turns \(first + 1)-\(last + 1)"
}

func warningTitle(for source: PipelineTrace.WarningMessage.Source) -> String {
    switch source {
    case .pipeline:
        return "Pipeline note"
    case .host:
        return "Runtime note"
    case .builtin:
        return "Builtin note"
    }
}

func warningIcon(for source: PipelineTrace.WarningMessage.Source) -> String {
    switch source {
    case .pipeline:
        return "info.circle"
    case .host:
        return "arrow.left.arrow.right.circle"
    case .builtin:
        return "gearshape"
    }
}

/// Find the first top-of-line TypeScript-style tool call expression in
/// `text` — `<identifier>({...})` — and return its source range. Returns nil
/// if no such expression is present. Used by the UI to surface the "draft"
/// call the model is about to execute alongside its narration.
///
/// The scanner walks character by character so it can balance parens, braces,
/// template literals, and quoted strings without a full TS parser.
func findToolCallExpressionRange(in text: String) -> Range<String.Index>? {
    let chars = Array(text)
    var i = 0
    var atLineStart = true
    while i < chars.count {
        if atLineStart {
            // Skip leading whitespace on the line.
            var j = i
            while j < chars.count && (chars[j] == " " || chars[j] == "\t") { j += 1 }
            if j < chars.count,
               chars[j].isLetter || chars[j] == "_" || chars[j] == "$" {
                // Walk an identifier.
                var k = j
                while k < chars.count,
                      chars[k].isLetter || chars[k].isNumber
                          || chars[k] == "_" || chars[k] == "$" {
                    k += 1
                }
                if k < chars.count && chars[k] == "(" {
                    // Walk balanced call: track nesting of (), [], {}, and
                    // quotes/templates so we end at the matching ).
                    if let endIdx = balancedCallEnd(chars, openParen: k) {
                        let startStringIdx = text.index(text.startIndex, offsetBy: j)
                        let endStringIdx = text.index(text.startIndex, offsetBy: endIdx + 1)
                        return startStringIdx..<endStringIdx
                    }
                }
            }
        }
        if chars[i] == "\n" {
            atLineStart = true
        } else {
            atLineStart = false
        }
        i += 1
    }
    return nil
}

/// Mutable state for a balanced-call scan. Extracted into its own type so
/// the tight character-dispatch loop below stays under the cyclomatic
/// complexity budget and each helper branch is obviously self-contained.
private struct BalancedCallScan {
    var paren = 0
    var brace = 0
    var bracket = 0
    var inString: Character?
    var inTemplate = false
    var escape = false

    var isBalanced: Bool {
        paren == 0 && brace == 0 && bracket == 0
    }
}

private func balancedCallEnd(_ chars: [Character], openParen: Int) -> Int? {
    var state = BalancedCallScan()
    var i = openParen
    while i < chars.count {
        let c = chars[i]
        if state.escape {
            state.escape = false
        } else if c == "\\" && (state.inString != nil || state.inTemplate) {
            state.escape = true
        } else if let quote = state.inString {
            if c == quote { state.inString = nil }
        } else if state.inTemplate {
            if c == "`" { state.inTemplate = false }
        } else if let finished = applyBalancedCallStep(c, state: &state, at: i) {
            return finished
        }
        i += 1
    }
    return nil
}

/// Dispatch a single character against a running BalancedCallScan. Returns
/// the byte index of the matched closing `)` iff that character completed the
/// call expression. Pulling this out of `balancedCallEnd` keeps the scanner
/// loop below SwiftLint's cyclomatic-complexity budget without losing
/// precision on what each structural character does.
private func applyBalancedCallStep(
    _ c: Character,
    state: inout BalancedCallScan,
    at position: Int
) -> Int? {
    switch c {
    case "\"", "'":
        state.inString = c
    case "`":
        state.inTemplate = true
    case "(":
        state.paren += 1
    case ")":
        state.paren -= 1
        if state.isBalanced {
            return position
        }
    case "{":
        state.brace += 1
    case "}":
        state.brace -= 1
    case "[":
        state.bracket += 1
    case "]":
        state.bracket -= 1
    default:
        break
    }
    return nil
}

func extractCallDraft(from text: String) -> String? {
    guard let range = findToolCallExpressionRange(in: text) else { return nil }
    let draft = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
    return draft.isEmpty ? nil : draft
}

func stripCallDraft(from text: String) -> String {
    guard let range = findToolCallExpressionRange(in: text) else {
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var result = text
    result.removeSubrange(range)
    return result
        .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
}
