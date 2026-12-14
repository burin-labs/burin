//
//  RunTimeline+Presentation.swift
//  BurinApp
//
//  Plain-language projections of a recorded run for the timeline: tool
//  titles, stop reasons, fragment provenance, and the run's exports.
//

import BurinCore
import Foundation

enum RunToolTitle {
    /// The tool's annotated title, or its name in words when it has none.
    /// Run tapes don't record titles yet, so they come from Burin's registry.
    static func title(for tool: String) -> String {
        // Host process dispatches record as `process:hostlib_tools_<tool>`; title the tool itself.
        var tool = tool
        for prefix in ["process:", "hostlib_tools_"] where tool.hasPrefix(prefix) {
            tool = String(tool.dropFirst(prefix.count))
        }
        // Some aliases (`glob`, `search`) carry their own title; the rest take the canonical tool's.
        if let title = ToolPresentation.title(for: tool) {
            return title
        }
        let words = tool.split(whereSeparator: { $0 == "_" || $0 == "-" }).joined(separator: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }
}

extension RunToolCall {
    /// The call's main argument in a few words ("pkg/manifest/types.go"), from the
    /// transcript's shared summarizer, or a host command's command line; nil when
    /// the tape kept neither.
    var subject: String? {
        guard let arguments = outcome.value?["value"]?.asDict?["arguments"],
              let json = try? arguments.jsonString(),
              let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        else { return hostCommand }
        let summary = ToolSummarizer.summarizeInput(name: tool, input: object)
        return summary.isEmpty ? nil : summary
    }

    /// A command the runtime ran on the host (`process:...`), not a tool the model called.
    var isHostCommand: Bool { tool.hasPrefix("process:") }

    /// A host command's command line. The tape keeps only a fingerprint of a host
    /// command's arguments; the line survives when the command policy recorded its request.
    var hostCommand: String? {
        guard isHostCommand,
              let request = outcome.value?["value"]?.asDict?["command_policy"]?.asDict?["context"]?.asDict?["request"]?.asDict
        else { return nil }
        if let argv = request["argv"]?.asList?.compactMap(RunText.text), !argv.isEmpty {
            return argv.joined(separator: " ")
        }
        return request["command"].flatMap(RunText.text).flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// One row of the call list: an entry, or back-to-back host commands whose command
/// lines the tape didn't keep, since identical "Run a command" rows say nothing.
struct RunRailItem: Identifiable, Equatable {
    let entries: [RunTimelineEntry]
    var id: UInt64 { entries[0].id }

    func contains(_ seq: UInt64?) -> Bool { entries.contains { $0.id == seq } }

    static func rows(_ entries: [RunTimelineEntry]) -> [Self] {
        var rows: [Self] = []
        for entry in entries {
            if let last = rows.last, unrecordedHostCommand(last.entries[0]), unrecordedHostCommand(entry) {
                rows[rows.count - 1] = Self(entries: last.entries + [entry])
            } else {
                rows.append(Self(entries: [entry]))
            }
        }
        return rows
    }

    private static func unrecordedHostCommand(_ entry: RunTimelineEntry) -> Bool {
        guard case .tool(let call) = entry else { return false }
        return call.isHostCommand && call.hostCommand == nil
    }
}

enum RunStopReason {
    /// Provider stop reasons in plain words; nil when there is no reason to show.
    static func words(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        switch raw.lowercased() {
        case "tool_use", "tool_calls", "function_call": return "Paused to call a tool"
        case "end_turn", "stop", "completed", "finished": return "Finished"
        case "max_tokens", "length", "max_output_tokens": return "Hit the token limit"
        case "stop_sequence": return "Hit a stop sequence"
        case "refusal", "content_filter": return "Declined to answer"
        case "pause_turn": return "Paused mid-turn"
        default: return raw.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

// MARK: - Fragment provenance

/// A model call's request text, fragment by fragment with provenance, for every
/// text field the inspector shows. Built once per call off the main thread, so
/// a keystroke or caret move only reads it.
struct RunCallFragments: Sendable, Equatable {
    struct Fragment: Sendable, Equatable {
        let run: RunSourcedRun
        let provenance: RunFragmentProvenance
    }

    /// A prompt file one field's text came from.
    struct File: Sendable, Equatable {
        let uri: String
        let name: String
        let renderID: String
    }

    struct Field: Sendable, Equatable {
        let fragments: [Fragment]
        let files: [File]
    }

    let callID: RunModelCall.ID
    let fields: [String: Field]

    /// The field names, in display order, of the request text Harn attributes.
    static func fieldName(message index: Int, block: Int? = nil) -> String {
        block.map { "messages[\(index)].content[\($0)]" } ?? "messages[\(index)]"
    }

    /// Every attributable text field: the system prompt, string message
    /// contents, and text content blocks.
    static func texts(of call: RunModelCall) -> [(field: String, text: String)] {
        var texts: [(String, String)] = []
        if let system = call.system { texts.append(("system", system)) }
        for (index, message) in call.messages.enumerated() {
            switch message.value?.asDict?["content"] {
            case .string(let text)?:
                texts.append((fieldName(message: index), text))
            case .list(let blocks)?:
                for (blockIndex, block) in blocks.enumerated() {
                    if let text = blockText(block) { texts.append((fieldName(message: index, block: blockIndex), text)) }
                }
            default:
                continue
            }
        }
        return texts
    }

    static func blockText(_ block: HarnValue) -> String? {
        let dict = block.asDict ?? [:]
        if case .string(let text)? = dict["text"] ?? dict["content"] { return text }
        return nil
    }

    static func build(_ call: RunModelCall, templates: RunTemplateFiles) -> RunCallFragments {
        var fields: [String: Field] = [:]
        for (field, text) in texts(of: call) {
            let fragments = call.sourcedRuns(field: field, text: text).map { run in
                Fragment(run: run, provenance: RunFragmentProvenance.of(run, in: call) { span in
                    call.renders[run.renderID ?? ""].flatMap { templates.expression(of: span, in: $0) }
                })
            }
            fields[field] = Field(fragments: fragments, files: files(in: fragments, call: call))
        }
        return RunCallFragments(callID: call.id, fields: fields)
    }

    private static func files(in fragments: [Fragment], call: RunModelCall) -> [File] {
        var seen = Set<String>()
        var files: [File] = []
        for fragment in fragments {
            let candidates = fragment.run.renderID.map { [$0] } ?? fragment.run.possibleRenderIDs
            for id in candidates {
                guard let render = call.renders[id] else { continue }
                let spanURI = fragment.run.span?.templateURI ?? ""
                let uri = spanURI.isEmpty ? render.templateURI : spanURI
                if seen.insert(uri).inserted {
                    files.append(File(uri: uri, name: RunFragmentProvenance.displayName(uri), renderID: id))
                }
            }
        }
        return files
    }
}

/// Prompt template files a run's view reads, each read once and kept by path.
final class RunTemplateFiles: Sendable {
    /// Maps a template URI to a file on disk, or nil when it isn't on this machine.
    let resolve: @Sendable (String) -> String?
    private let cache = MutexBox<[String: [String]?]>(initialState: [:])

    init(resolve: @escaping @Sendable (String) -> String?) {
        self.resolve = resolve
    }

    func lines(of uri: String) -> [String]? {
        guard let path = resolve(uri) else { return nil }
        if let cached = cache.withLock({ $0[path] }) { return cached }
        let read = (try? String(contentsOfFile: path, encoding: .utf8))?.components(separatedBy: "\n")
        cache.withLock { $0[path] = read }
        return read
    }

    /// The `{{ … }}` source of a value Harn recorded a line and column for.
    func expression(of span: RunPromptSpan, in render: RunPromptRender) -> String? {
        guard span.templateLine > 0, span.templateCol > 0,
              let source = lines(of: span.templateURI.isEmpty ? render.templateURI : span.templateURI),
              source.indices.contains(span.templateLine - 1) else { return nil }
        let tail = source[span.templateLine - 1].dropFirst(span.templateCol - 1)
        guard let open = tail.range(of: "{{"), let close = tail.range(of: "}}", range: open.upperBound..<tail.endIndex) else {
            return nil
        }
        return tail[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespaces)
    }
}

/// Where one fragment of request text came from, in words.
struct RunFragmentProvenance: Sendable, Equatable {
    enum Kind: Equatable {
        /// Template text: editable in the change set.
        case templateText
        /// A value filled in at render time: read-only.
        case filledIn
        /// Several recorded renders match these bytes; none is a proven source.
        case ambiguous
        /// Text no prompt file produced: read-only.
        case unmapped
    }

    let kind: Kind
    /// `system.harn.prompt line 7`, or nil for unmapped text.
    let location: String?
    let detail: String
    /// Text the runtime put in the request on its own (a Harn built-in prompt, or
    /// no prompt file at all); the inspector folds it away under the editable text.
    var runtimeAdded = false

    var isEditable: Bool { kind == .templateText }

    static func of(_ run: RunSourcedRun, in call: RunModelCall, expression: (RunPromptSpan) -> String?) -> Self {
        if !run.possibleRenderIDs.isEmpty {
            let files = Set(run.possibleRenderIDs.compactMap { call.renders[$0]?.templateURI })
                .sorted().map(displayName).joined(separator: ", ")
            return Self(
                kind: .ambiguous,
                location: String(localized: "Multiple possible sources"),
                detail: String.localizedStringWithFormat(
                    String(localized: "This text matches multiple recorded prompts (%@). The recording does not identify which one supplied it, so it cannot be edited from this view."),
                    files
                )
            )
        }
        guard let renderID = run.renderID, let render = call.renders[renderID] else {
            return Self(
                kind: .unmapped,
                location: nil,
                detail: "Not from a prompt file: the runtime added this text, so there's no source to edit.",
                runtimeAdded: true
            )
        }
        let templateURI = run.span.map { $0.templateURI.isEmpty ? render.templateURI : $0.templateURI } ?? render.templateURI
        if templateURI.hasPrefix("std://") {
            let file = displayName(templateURI)
            return Self(
                kind: .unmapped,
                location: file,
                detail: "From Harn's built-in prompt \(file): the runtime adds it, so there's no project file to edit.",
                runtimeAdded: true
            )
        }
        guard let span = run.span else {
            let file = displayName(render.templateURI)
            return Self(kind: .unmapped, location: file, detail: "From \(file); Harn didn't record which part.")
        }
        let file = displayName(span.templateURI.isEmpty ? render.templateURI : span.templateURI)
        let place: String
        switch render.sourceLine(of: span) {
        case .recorded(let line, _): place = "\(file) line \(line)"
        case .anchored(let line, let anchor): place = "\(file) near line \(line) (\(anchor))"
        case .notRecorded: place = "\(file), line not recorded"
        }
        if span.isInterpolated {
            let source = expression(span).map { "Filled in from `\($0)`, \(place)" } ?? "Filled-in value, \(place)"
            return Self(
                kind: .filledIn,
                location: place,
                detail: source + ". It comes from the run's inputs, so edit the template around it instead."
            )
        }
        if span.isContainer {
            return Self(kind: .unmapped, location: place, detail: "From \(place).")
        }
        return Self(kind: .templateText, location: place, detail: "From \(place). Type to stage an edit.")
    }

    static func displayName(_ uri: String) -> String {
        var trimmed = uri
        for prefix in ["std://", "file://", "@/"] where trimmed.hasPrefix(prefix) {
            trimmed = String(trimmed.dropFirst(prefix.count))
        }
        return trimmed.split(separator: "/").suffix(3).joined(separator: "/")
    }
}

/// A stretch of consecutive fragments that are all runtime-added or all not.
struct RunFragmentSegment: Equatable {
    let range: Range<Int>
    let runtimeAdded: Bool

    /// Splits a field where its origin changes. Whitespace between stretches stays
    /// with the stretch before it, so a runtime newline never cuts editable text in
    /// two. Without `foldRuntime` the whole field is one ordinary stretch.
    static func split(_ fragments: [(runtimeAdded: Bool, isBlank: Bool)], foldRuntime: Bool) -> [Self] {
        guard !fragments.isEmpty else { return [] }
        guard foldRuntime else { return [Self(range: 0..<fragments.count, runtimeAdded: false)] }
        var segments: [Self] = []
        for (index, fragment) in fragments.enumerated() {
            if let last = segments.last, fragment.isBlank || last.runtimeAdded == fragment.runtimeAdded {
                segments[segments.count - 1] = Self(range: last.range.lowerBound..<index + 1, runtimeAdded: last.runtimeAdded)
            } else {
                segments.append(Self(range: index..<index + 1, runtimeAdded: fragment.runtimeAdded))
            }
        }
        return segments
    }
}

// MARK: - Exports

enum RunTimelineExport {
    /// The selected call's request as sent: settings, system prompt, messages and tools.
    static func requestJSON(_ call: RunModelCall) -> String {
        var request = call.request.value ?? [:]
        request["messages"] = .list(call.messages.map { $0.value ?? .string("(stored file missing)") })
        return (try? HarnValue.dict(request).jsonString(prettyPrinted: true)) ?? "{}"
    }

    static func markdown(runName: String, timeline: RunTimeline) -> String {
        var lines = ["# Run \(runName)", ""]
        lines.append("\(timeline.modelCalls.count) model calls, \(timeline.toolCalls.count) tool calls.")
        lines.append("")
        for entry in timeline.entries {
            switch entry {
            case .model(let call):
                lines.append("## Model call \(call.index)")
                lines.append("")
                let facts = [
                    call.model.map { "Model: \($0)" },
                    RunStopReason.words(call.stopReason),
                    call.inputTokens.map { "\($0) tokens in, \(call.outputTokens ?? 0) out" }
                ].compactMap { $0 }
                lines.append(facts.joined(separator: ". ") + (facts.isEmpty ? "" : "."))
                if let text = call.responseText, !text.isEmpty {
                    lines += ["", text]
                }
                for toolCall in call.responseToolCalls {
                    let name = toolCall.asDict?["name"].flatMap(RunText.text) ?? "tool"
                    lines.append("- Asked to \(RunToolTitle.title(for: name).lowercased()) (`\(name)`)")
                }
                lines.append("")
            case .tool(let call):
                lines.append("### \(RunToolTitle.title(for: call.tool)) (`\(call.tool)`), \(call.outcomeKind)")
                lines += ["", "```", call.outcomeText, "```", ""]
            }
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Redacted export

extension RunTimeline {
    /// The recording's lines as the timeline shows them: every record, and every
    /// inline payload inside it, through the event inspector's redactor. A line
    /// that isn't JSON (an unfinished last line) is left out rather than copied raw.
    static func redactedJSONL(_ data: Data) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var out: [String] = []
        for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            guard let record = try? JSONDecoder().decode(HarnValue.self, from: Data(line)) else { continue }
            let redacted = TestbenchPayloadRedactor.redact(redactingInlinePayloads(record, encoder: encoder))
            if let bytes = try? encoder.encode(redacted), let text = String(data: bytes, encoding: .utf8) {
                out.append(text)
            }
        }
        return out.joined(separator: "\n") + (out.isEmpty ? "" : "\n")
    }

    /// Harn stores small payloads as JSON text in a `text` field; redact what that text holds.
    private static func redactingInlinePayloads(_ value: HarnValue, encoder: JSONEncoder) -> HarnValue {
        switch value {
        case .dict(var dict):
            if case .string(let text)? = dict["text"],
               let inner = try? JSONDecoder().decode(HarnValue.self, from: Data(text.utf8)),
               inner.asDict != nil || inner.asList != nil,
               let bytes = try? encoder.encode(TestbenchPayloadRedactor.redact(inner)),
               let redacted = String(data: bytes, encoding: .utf8) {
                dict["text"] = .string(redacted)
            }
            return .dict(dict.mapValues { redactingInlinePayloads($0, encoder: encoder) })
        case .list(let items):
            return .list(items.map { redactingInlinePayloads($0, encoder: encoder) })
        default:
            return value
        }
    }
}
