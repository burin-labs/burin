//
//  TestbenchTape+RunTimeline.swift
//  BurinApp
//
//  Read-only timeline projection of Harn's run-tape and prompt-source contracts.
//
//  Opening a run builds an index of small per-call facts in one parallel pass
//  and never decodes a call's messages; `detail(of:)` decodes one call's
//  request, messages and prompt renders when that call is selected.
//

import BurinCore
import Foundation

// MARK: - Timeline index

struct RunTimeline: Sendable {
    /// Newest tape format a human reviewed this decoder against; the build
    /// fails when pinned Harn writes newer (`spec/run-tape-decoder.json`).
    static let newestSupportedVersion = RunTapeFormat.newestReviewed

    let version: Int
    /// The recording ends mid-record: the run was still going, or stopped
    /// while writing. Everything before that record is here.
    let isIncomplete: Bool
    let entries: [RunTimelineEntry]
    let modelCalls: [RunModelCallSummary]
    let toolCalls: [RunToolCall]
    /// Seq of the first record of any kind.
    let firstSeq: UInt64
    /// The session nonces Harn read for its directive envelopes. Only an
    /// envelope carrying one of them is Harn's; anything else is the person's.
    let directiveNonces: Set<String>
    private let source: RunTapeSource

    static let directiveNonceKey = "runtime.directive_nonce"

    /// Whether `text` is a directive envelope Harn added to the conversation,
    /// rather than words the person typed.
    func isHarnDirective(_ text: String) -> Bool {
        guard text.hasPrefix("<context-directives "), let open = text.firstIndex(of: ">") else { return false }
        let tag = text[..<open]
        return directiveNonces.contains { tag.contains("nonce=\"\($0)\"") }
    }
    private let entryBySeq: [UInt64: RunTimelineEntry]
    private let toolsAfter: [Int: [RunToolCall]]

    var isEmpty: Bool { entries.isEmpty }

    func entry(seq: UInt64) -> RunTimelineEntry? { entryBySeq[seq] }

    func modelCall(index: Int) -> RunModelCallSummary? {
        modelCalls.first { $0.index == index }
    }

    /// The first call of the agent's own turn: where a prompt edit changes the work.
    var firstAgentCall: RunModelCallSummary? { modelCalls.first(where: \.isAgentTurn) }

    /// Tool calls the run dispatched between model call `index` and the next.
    func toolCalls(after index: Int) -> [RunToolCall] { toolsAfter[index] ?? [] }

    /// System-prompt coverage over every call that recorded attribution.
    var systemCoverage: RunCoverage {
        modelCalls.compactMap(\.attribution).reduce(RunCoverage(bytes: 0, attributed: 0)) {
            RunCoverage(bytes: $0.bytes + $1.system.bytes, attributed: $0.attributed + $1.system.attributed)
        }
    }

    fileprivate init(
        version: Int, isIncomplete: Bool, firstSeq: UInt64, entries: [RunTimelineEntry],
        directiveNonces: Set<String> = [], source: RunTapeSource
    ) {
        self.version = version
        self.isIncomplete = isIncomplete
        self.firstSeq = firstSeq
        self.directiveNonces = directiveNonces
        self.entries = entries
        self.source = source
        var models: [RunModelCallSummary] = []
        var tools: [RunToolCall] = []
        for entry in entries {
            switch entry {
            case .model(let call): models.append(call)
            case .tool(let call): tools.append(call)
            }
        }
        modelCalls = models
        toolCalls = tools
        entryBySeq = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        toolsAfter = Dictionary(grouping: tools, by: \.afterCalls)
    }
}

enum RunTimelineError: LocalizedError, Equatable {
    case newerFormat(Int)
    /// A record that isn't the recording's unfinished last line, with what is wrong in it.
    case invalidRecord(line: Int, reason: String)

    var errorDescription: String? {
        switch self {
        case .newerFormat(let version):
            return String(localized: "This run was recorded by a newer Harn (format \(version)); this build reads up to format \(RunTimeline.newestSupportedVersion). Update Burin to open it.")
        case .invalidRecord(let line, let reason):
            return String(localized: "Line \(line) of this recording is damaged (\(reason)), so the run can't be shown.")
        }
    }

    static func reason(_ error: Error) -> String {
        func path(_ context: DecodingError.Context, _ key: CodingKey? = nil) -> String {
            (context.codingPath + (key.map { [$0] } ?? [])).map(\.stringValue).joined(separator: ".")
        }
        switch error as? DecodingError {
        case .keyNotFound(let key, let context)?: return "`\(path(context, key))` is missing"
        case .typeMismatch(_, let context)?, .valueNotFound(_, let context)?:
            return "`\(path(context))` has the wrong type"
        case .dataCorrupted?: return "it isn't valid JSON"
        default: return error.localizedDescription
        }
    }
}

enum RunTimelineEntry: Identifiable, Sendable, Equatable {
    case model(RunModelCallSummary)
    case tool(RunToolCall)

    var id: UInt64 {
        switch self {
        case .model(let call): return call.seq
        case .tool(let call): return call.seq
        }
    }
}

struct RunCoverage: Sendable, Equatable, Decodable {
    let bytes: UInt64
    let attributed: UInt64

    /// Whole percent, or nil when there was nothing to cover.
    var percent: Int? {
        guard bytes > 0 else { return nil }
        return Int((Double(attributed) / Double(bytes) * 100).rounded(.down))
    }
}

struct RunCallAttribution: Sendable, Equatable, Decodable {
    let segments: [RunAttributedSegment]
    let system: RunCoverage
    let prompt: RunCoverage

    private enum CodingKeys: String, CodingKey {
        case segments, systemBytes = "system_bytes", systemAttributed = "system_attributed"
        case promptBytes = "prompt_bytes", promptAttributed = "prompt_attributed"
    }

    init(from decoder: Decoder) throws {
        // Harn writes every field; a missing or mistyped one is a broken recording, not "no attribution".
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func count(_ key: CodingKeys) throws -> UInt64 { try c.decode(UInt64.self, forKey: key) }
        segments = try c.decode([RunAttributedSegment].self, forKey: .segments)
        system = RunCoverage(bytes: try count(.systemBytes), attributed: try count(.systemAttributed))
        prompt = RunCoverage(bytes: try count(.promptBytes), attributed: try count(.promptAttributed))
    }
}

struct RunAttributedSegment: Sendable, Equatable, Decodable {
    /// `system`, `messages[i]`, or `messages[i].content[j]`.
    let field: String
    /// UTF-8 byte offsets into that field's text.
    let start: Int
    let end: Int
    let renderID: String

    private enum CodingKeys: String, CodingKey { case field, start, end, renderID = "render_id" }

    init(field: String, start: Int, end: Int, renderID: String) {
        (self.field, self.start, self.end, self.renderID) = (field, start, end, renderID)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        field = try c.decode(String.self, forKey: .field)
        start = try c.decode(Int.self, forKey: .start)
        end = try c.decode(Int.self, forKey: .end)
        renderID = try c.decode(String.self, forKey: .renderID)
        guard 0 <= start, start <= end else {
            throw RunRecordFlaw("an attribution for `\(field)` runs from byte \(start) to \(end)")
        }
    }
}

/// What is wrong with a record that decoded as JSON but breaks Harn's contract.
struct RunRecordFlaw: LocalizedError {
    let reason: String
    init(_ reason: String) { self.reason = reason }
    var errorDescription: String? { reason }
}

enum RunUTF8 {
    /// Whether `offset` falls between characters of `bytes` (or at either end).
    static func isBoundary(_ offset: Int, in bytes: [UInt8]) -> Bool {
        guard offset >= 0, offset <= bytes.count else { return false }
        return offset == bytes.count || bytes[offset] & 0xC0 != 0x80
    }
}

/// A recorded value: present, deliberately not recorded, or recorded but unreadable now.
enum RunStored<Value: Sendable & Equatable>: Sendable, Equatable {
    case recorded(Value)
    case notRecorded
    /// The record names a stored file that is no longer next to the recording.
    case fileMissing
    case unreadable

    var value: Value? {
        if case .recorded(let value) = self { return value }
        return nil
    }
}

/// One model call's full request, decoded on selection.
struct RunModelCall: Identifiable, Sendable, Equatable {
    var id: UInt64 { summary.seq }
    let summary: RunModelCallSummary
    /// The request without its messages.
    let request: RunStored<[String: HarnValue]>
    let messages: [RunStored<HarnValue>]
    /// Prompt renders this call's attribution names, by render id.
    let renders: [String: RunPromptRender]
    /// Effort as the request states it, read before redaction hid the thinking config.
    let effort: String?
    /// Attribution by field, checked against that field's text: every offset is
    /// in range and between characters. A field redaction changed has none.
    let segmentsByField: [String: [RunAttributedSegment]]

    var model: String? { request.value?["model"].flatMap(RunText.text) ?? summary.model }
    var provider: String? { request.value?["provider"].flatMap(RunText.text) ?? summary.provider }
    var system: String? { request.value?["system"].flatMap(RunText.text) }

    /// The thinking config (or reasoning mode), plus who chose it.
    static func effort(of request: [String: HarnValue]?) -> String? {
        var parts: [String] = []
        if let thinking = request?["thinking"]?.asDict {
            for key in ["mode", "effort", "level"] {
                if let text = thinking[key].flatMap(RunText.compact) { parts.append(key == "mode" ? "thinking \(text)" : text) }
            }
            if let budget = thinking["budget_tokens"]?.asInt { parts.append("\(budget) token budget") }
        } else if let thinking = request?["thinking"].flatMap(RunText.compact) {
            parts.append("thinking \(thinking)")
        }
        if let mode = request?["reasoning_mode"].flatMap(RunText.compact) { parts.append(mode) }
        if let source = request?["reasoning_effort_source"].flatMap(RunText.compact) { parts.append("set by \(source)") }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    var tools: [HarnValue] { request.value?["native_tools"]?.asList ?? [] }

    var toolNames: [String] {
        tools.compactMap { tool in
            let dict = tool.asDict
            return (dict?["name"] ?? dict?["function"]?.asDict?["name"]).flatMap(RunText.text)
        }
    }

    /// Request fields other than the ones the inspector shows on their own.
    var otherRequestFields: [String: HarnValue] {
        (request.value ?? [:]).filter { !["system", "native_tools", "model", "provider"].contains($0.key) }
    }
}

struct RunToolCall: Identifiable, Sendable, Equatable {
    var id: UInt64 { seq }
    let seq: UInt64
    let callID: String
    let tool: String
    /// Model calls made before this dispatch began.
    let afterCalls: Int
    /// Harn's `RecordedToolResult`: `{kind: ok|categorized|thrown|..., ...}`.
    let outcome: RunStored<[String: HarnValue]>
    let effectPaths: [String]
    let unservable: String?

    var outcomeKind: String {
        switch outcome {
        case .recorded(let value): return value["kind"].flatMap(RunText.text) ?? "recorded"
        case .notRecorded: return "not recorded"
        case .fileMissing: return "stored file missing"
        case .unreadable: return "unreadable"
        }
    }

    var outcomeText: String {
        guard let outcome = outcome.value else { return "" }
        if let value = outcome["value"] {
            if case .string(let text) = value { return text }
            // Agent tool dispatches return a receipt; its `result` is what the model saw.
            if let receipt = value.asDict,
               let result = (receipt["rendered_result"] ?? receipt["result"]).flatMap(RunText.text) {
                return result
            }
            return (try? value.jsonString(prettyPrinted: true)) ?? value.description
        }
        return outcome["message"].flatMap(RunText.text) ?? ""
    }
}

// MARK: - Prompt renders

struct RunPromptRender: Sendable, Equatable {
    let renderID: String
    let templateURI: String
    let spans: [RunPromptSpan]
    /// Recorded-line values by their output edges, and recorded-line `if`s and
    /// loops: what `sourceLine(of:)` anchors plain text to, indexed once.
    private let valuesByEdge: [Int: [Int]]
    private let blocks: [Int]

    init(renderID: String, templateURI: String, spans: [RunPromptSpan]) {
        self.renderID = renderID
        self.templateURI = templateURI
        self.spans = spans
        var valuesByEdge: [Int: [Int]] = [:]
        var blocks: [Int] = []
        for (index, span) in spans.enumerated() where span.templateLine > 0 {
            if span.kind == "expr" {
                valuesByEdge[span.outputStart, default: []].append(index)
                valuesByEdge[span.outputEnd, default: []].append(index)
            } else if span.isContainer, span.kind != "include" {
                blocks.append(index)
            }
        }
        self.valuesByEdge = valuesByEdge
        self.blocks = blocks
    }

    /// The innermost span covering a byte offset of the rendered text. A leaf
    /// (text or value) wins over the `if`, loop or include that contains it.
    func span(at offset: Int) -> RunPromptSpan? {
        spans(at: [offset])[0]
    }

    /// `span(at:)` for ascending offsets in one sweep, so the cost follows how
    /// deeply spans nest rather than how many there are.
    func spans(at offsets: [Int]) -> [RunPromptSpan?] {
        RunInnermost.covering(offsets, in: spans, start: \.outputStart, end: \.outputEnd) { lhs, rhs in
            let (l, r) = (lhs.outputEnd - lhs.outputStart, rhs.outputEnd - rhs.outputStart)
            return l != r ? l < r : (!lhs.isContainer && rhs.isContainer)
        }.map { $0.map { spans[$0] } }
    }

    /// Prefer the span's recorded location; older tapes may only have neighboring anchors.
    func sourceLine(of span: RunPromptSpan) -> RunSourceLine {
        if span.templateLine > 0 {
            return .recorded(line: span.templateLine, column: max(1, span.templateCol))
        }
        func sibling(_ other: RunPromptSpan) -> Bool {
            other.templateURI == span.templateURI && other.includeChain == span.includeChain
        }
        let adjacent = ((valuesByEdge[span.outputStart] ?? []) + (valuesByEdge[span.outputEnd] ?? [])).sorted()
        if let value = adjacent.lazy.map({ spans[$0] }).first(where: {
            sibling($0) && ($0.outputEnd == span.outputStart || $0.outputStart == span.outputEnd)
        }) {
            return .anchored(line: value.templateLine, anchor: "the filled-in value next to it")
        }
        if let block = blocks.lazy.map({ spans[$0] })
            .filter({ sibling($0) && $0.outputStart <= span.outputStart && span.outputEnd <= $0.outputEnd })
            .min(by: { ($0.outputEnd - $0.outputStart) < ($1.outputEnd - $1.outputStart) }) {
            return .anchored(line: block.templateLine, anchor: block.kind == "if" ? "the `if` around it" : "the loop around it")
        }
        return .notRecorded
    }
}

enum RunInnermost {
    /// For each ascending offset, the index of the best interval covering it,
    /// where `better` orders intervals as `min(by:)` does and ties go to the
    /// earlier interval. One sweep keeps only the intervals covering the current offset.
    static func covering<Item>(
        _ offsets: [Int], in items: [Item], start: (Item) -> Int, end: (Item) -> Int,
        better: (Item, Item) -> Bool
    ) -> [Int?] {
        let order = items.indices.sorted { (start(items[$0]), $0) < (start(items[$1]), $1) }
        var next = 0
        var active: [Int] = []
        var result: [Int?] = []
        result.reserveCapacity(offsets.count)
        for offset in offsets {
            while next < order.count, start(items[order[next]]) <= offset {
                active.append(order[next])
                next += 1
            }
            active.removeAll { end(items[$0]) <= offset }
            var best: Int?
            for index in active {
                guard let current = best else { best = index; continue }
                if better(items[index], items[current]) || (!better(items[current], items[index]) && index < current) {
                    best = index
                }
            }
            result.append(best)
        }
        return result
    }
}

enum RunSourceLine: Sendable, Equatable {
    /// Harn recorded this span's own line.
    case recorded(line: Int, column: Int)
    /// Harn recorded no line for this text; `line` is a neighbour's recorded line.
    case anchored(line: Int, anchor: String)
    case notRecorded
}

struct RunPromptSpan: Sendable, Equatable {
    let templateURI: String
    let templateRevision: String?
    let templateLine: Int
    let templateCol: Int
    let outputStart: Int
    let outputEnd: Int
    /// Harn's `PromptSpanKind`: text, expr, legacy_bare, if, for_iteration, include.
    let kind: String
    let boundValue: String?
    /// The including call's span, outermost last.
    let includeChain: [RunPromptSpanFrame]

    var isInterpolated: Bool { kind == "expr" || kind == "legacy_bare" }
    var isContainer: Bool { ["if", "for_iteration", "include"].contains(kind) }
}

struct RunPromptSpanFrame: Sendable, Equatable {
    let templateURI: String
    let templateRevision: String?
    let templateLine: Int
}

enum RunText {
    static func text(_ value: HarnValue) -> String? {
        if case .string(let text) = value { return text }
        return nil
    }

    static func compact(_ value: HarnValue) -> String? {
        switch value {
        case .nilValue: return nil
        case .string(let text): return text.isEmpty ? nil : text
        case .dict(let dict) where dict.isEmpty: return nil
        default: return (try? value.jsonString()) ?? value.description
        }
    }
}

// MARK: - Indexing

extension RunTimeline {
    /// Index a tape without decoding any call's messages. Lines decode in
    /// parallel; call it off the main thread.
    static func index(tapeAt url: URL) throws -> RunTimeline {
        let source = try RunTapeSource(url: url)
        guard let headerRange = source.lines.first else { throw TestbenchTapeError.emptyTape }
        let header: IndexHeader
        do {
            header = try JSONDecoder().decode(IndexHeader.self, from: source.data[headerRange])
        } catch {
            throw TestbenchTapeError.invalidHeader
        }
        if header.version > newestSupportedVersion { throw RunTimelineError.newerFormat(header.version) }

        let lines = Array(source.lines.dropFirst())
        var decoded = [IndexedLine?](repeating: nil, count: lines.count)
        let failure = MutexBox<(offset: Int, reason: String)?>(initialState: nil)
        decoded.withUnsafeMutableBufferPointer { results in
            let results = UncheckedBuffer(results)
            DispatchQueue.concurrentPerform(iterations: lines.count) { offset in
                do {
                    results.buffer[offset] = try source.indexLine(lines[offset])
                } catch {
                    let reason = RunTimelineError.reason(error)
                    failure.withLock { if offset < ($0?.offset ?? .max) { $0 = (offset, reason) } }
                }
            }
        }
        // Harn writes each record as one line as it happens, so a live or
        // killed run can end mid-line. Open what came before it.
        var isIncomplete = false
        if let failed = failure.withLock({ $0 }) {
            guard failed.offset == lines.count - 1, source.data.last != 0x0A else {
                throw RunTimelineError.invalidRecord(line: failed.offset + 2, reason: failed.reason)
            }
            decoded.removeLast()
            isIncomplete = true
        }

        var entries: [RunTimelineEntry] = []
        var renderLines: [String: RunTapeLine] = [:]
        var callLines: [UInt64: RunTapeLine] = [:]
        var firstSeq: UInt64?
        var modelCount = 0
        var directiveNonces: Set<String> = []
        for (offset, line) in decoded.enumerated() {
            guard let line else { continue }
            firstSeq = min(firstSeq ?? line.seq, line.seq)
            switch line.item {
            case .model(let callIndex, let requestID, let response, let attribution, let role):
                modelCount += 1
                callLines[line.seq] = RunTapeLine(range: lines[offset], number: offset + 2)
                entries.append(.model(RunModelCallSummary(
                    seq: line.seq, index: callIndex ?? modelCount, requestID: requestID,
                    response: response, attribution: attribution, role: role
                )))
            case .tool(let call):
                entries.append(.tool(call))
            case .render(let id):
                renderLines[id] = RunTapeLine(range: lines[offset], number: offset + 2)
            case .directiveNonce(let nonce):
                directiveNonces.insert(nonce)
            case .other:
                continue
            }
        }
        entries.sort { $0.id < $1.id }
        return RunTimeline(
            version: header.version,
            isIncomplete: isIncomplete,
            firstSeq: firstSeq ?? 0,
            entries: entries,
            directiveNonces: directiveNonces,
            source: RunTapeSource(copying: source, callLines: callLines, renderLines: renderLines)
        )
    }

    /// Decode one model call's request, messages and prompt renders, redacted
    /// for display. Throws when its attribution doesn't fit the text it names.
    func detail(of call: RunModelCallSummary) throws -> RunModelCall {
        guard let line = source.callLines[call.seq], let payload = source.payload(of: line.range) else {
            return RunModelCall(summary: call, request: .unreadable, messages: [], renders: [:], effort: nil, segmentsByField: [:])
        }
        let segments = call.attribution?.segments ?? []
        var renders: [String: RunPromptRender] = [:]
        for id in Set(segments.map(\.renderID)) {
            guard let renderLine = source.renderLines[id] else { continue }
            do {
                if let render = try source.render(at: renderLine.range) { renders[id] = render }
            } catch {
                throw RunTimelineError.invalidRecord(line: renderLine.number, reason: RunTimelineError.reason(error))
            }
        }
        let request = source.resolveDict(payload["request"])
        let messages = (payload["messages"]?.asList ?? []).map(source.resolveValue)
        let recorded = RunModelCall(
            summary: call, request: request, messages: messages, renders: renders,
            effort: RunModelCall.effort(of: request.value), segmentsByField: [:]
        )
        let recordedTexts = Dictionary(RunCallFragments.texts(of: recorded), uniquingKeysWith: { first, _ in first })
        var byField: [String: [RunAttributedSegment]] = [:]
        // A field whose stored file is missing shows as missing; its attribution has nothing to fit.
        for segment in segments {
            guard let text = recordedTexts[segment.field] else { continue }
            do {
                try Self.check(segment, text: text, render: renders[segment.renderID])
            } catch {
                throw RunTimelineError.invalidRecord(line: line.number, reason: RunTimelineError.reason(error))
            }
            byField[segment.field, default: []].append(segment)
        }
        let shown = RunModelCall(
            summary: call, request: request.redacted, messages: messages.map(\.redacted), renders: renders,
            effort: recorded.effort, segmentsByField: [:]
        )
        // Redaction can change a field's text, which moves every offset after the change.
        for (field, text) in RunCallFragments.texts(of: shown) where recordedTexts[field] != text {
            byField[field] = nil
        }
        return RunModelCall(
            summary: call, request: shown.request, messages: shown.messages, renders: renders,
            effort: recorded.effort, segmentsByField: byField
        )
    }

    /// A segment fits its field's text, and its render's span edges inside it
    /// fall between characters.
    private static func check(_ segment: RunAttributedSegment, text: String, render: RunPromptRender?) throws {
        let bytes = Array(text.utf8)
        guard segment.end <= bytes.count else {
            throw RunRecordFlaw("an attribution for `\(segment.field)` ends at byte \(segment.end) of \(bytes.count)")
        }
        guard RunUTF8.isBoundary(segment.start, in: bytes), RunUTF8.isBoundary(segment.end, in: bytes) else {
            throw RunRecordFlaw("an attribution for `\(segment.field)` splits a character")
        }
        for span in render?.spans ?? [] {
            for edge in [span.outputStart, span.outputEnd] where segment.start + edge < segment.end {
                guard RunUTF8.isBoundary(segment.start + edge, in: bytes) else {
                    throw RunRecordFlaw("a prompt span in `\(segment.field)` splits a character")
                }
            }
        }
    }
}

// MARK: - Source-mapped text

/// One run of a request text field, either unattributed or produced by a
/// prompt render (and, when the render recorded spans, by one template span).
struct RunSourcedRun: Sendable, Equatable {
    let text: String
    let renderID: String?
    let span: RunPromptSpan?
    var possibleRenderIDs: [String] = []
}

extension RunModelCall {
    /// Split one request text field into runs by the segments that attribute it.
    /// Multiple matching renders are candidates, not proof of a unique source.
    func sourcedRuns(field: String, text: String) -> [RunSourcedRun] {
        let bytes = Array(text.utf8)
        // `detail(of:)` checked these offsets against this field's text.
        let segments = (segmentsByField[field] ?? []).filter { $0.start < $0.end }
        guard !segments.isEmpty else { return [RunSourcedRun(text: text, renderID: nil, span: nil)] }
        var cuts = Set([0, bytes.count])
        for segment in segments {
            cuts.insert(segment.start)
            cuts.insert(segment.end)
            for span in renders[segment.renderID]?.spans ?? [] {
                for edge in [span.outputStart, span.outputEnd] {
                    let absolute = segment.start + edge
                    if absolute > segment.start && absolute < segment.end { cuts.insert(absolute) }
                }
            }
        }
        let ordered = cuts.sorted()
        let starts = Array(ordered.dropLast())
        let starting = Dictionary(grouping: segments, by: \.start)
        let ending = Dictionary(grouping: segments, by: \.end)
        var active: [String: Int] = [:]
        let candidates = starts.map { start -> [String] in
            for segment in ending[start] ?? [] {
                let remaining = (active[segment.renderID] ?? 0) - 1
                active[segment.renderID] = remaining > 0 ? remaining : nil
            }
            for segment in starting[start] ?? [] { active[segment.renderID, default: 0] += 1 }
            return active.keys.sorted()
        }
        // Cuts include every segment edge, so a segment covering a piece's start covers the whole piece.
        let ownerIndices = RunInnermost.covering(starts, in: segments, start: \.start, end: \.end) {
            ($0.end - $0.start) < ($1.end - $1.start)
        }
        let owners = ownerIndices.map { $0.map { segments[$0] } }
        var offsetsBySegment: [Int: [Int]] = [:]
        for (piece, owner) in ownerIndices.enumerated() {
            if let owner { offsetsBySegment[owner, default: []].append(piece) }
        }
        var spanOfPiece = [RunPromptSpan?](repeating: nil, count: starts.count)
        for (index, pieces) in offsetsBySegment {
            let segment = segments[index]
            guard let render = renders[segment.renderID] else { continue }
            for (piece, span) in zip(pieces, render.spans(at: pieces.map { starts[$0] - segment.start })) {
                spanOfPiece[piece] = span
            }
        }
        var runs: [RunSourcedRun] = []
        for (pieceIndex, (lower, upper)) in zip(ordered, ordered.dropFirst()).enumerated() where lower < upper {
            let piece = String(bytes: bytes[lower..<upper], encoding: .utf8) ?? ""
            let alternatives = candidates[pieceIndex].count > 1 ? candidates[pieceIndex] : []
            let owner = alternatives.isEmpty ? owners[pieceIndex] : nil
            let span = alternatives.isEmpty ? spanOfPiece[pieceIndex] : nil
            if let last = runs.last, last.renderID == owner?.renderID, last.span == span,
               last.possibleRenderIDs == alternatives {
                runs[runs.count - 1] = RunSourcedRun(
                    text: last.text + piece, renderID: last.renderID, span: span, possibleRenderIDs: alternatives
                )
            } else {
                runs.append(RunSourcedRun(
                    text: piece, renderID: owner?.renderID, span: span, possibleRenderIDs: alternatives
                ))
            }
        }
        return runs
    }
}

// MARK: - Tape bytes

/// One record line: its bytes and its 1-based line number, for errors.
private struct RunTapeLine: Sendable {
    let range: Range<Int>
    let number: Int
}

extension RunStored where Value == [String: HarnValue] {
    /// The value as the event inspector shows it: secrets and hidden reasoning removed.
    var redacted: Self {
        if case .recorded(let dict) = self { return .recorded(TestbenchPayloadRedactor.redact(dict)) }
        return self
    }
}

extension RunStored where Value == HarnValue {
    var redacted: Self {
        if case .recorded(let value) = self { return .recorded(TestbenchPayloadRedactor.redact(value)) }
        return self
    }
}

/// The tape's bytes, its line ranges, and where each call and render line is.
private struct RunTapeSource: Sendable {
    let data: Data
    let lines: [Range<Int>]
    let sidecarURL: URL
    var callLines: [UInt64: RunTapeLine] = [:]
    var renderLines: [String: RunTapeLine] = [:]

    init(url: URL) throws {
        data = try Data(contentsOf: url, options: .alwaysMapped)
        sidecarURL = URL(fileURLWithPath: url.path + ".cas", isDirectory: true)
        lines = Self.lineRanges(data)
    }

    init(copying source: RunTapeSource, callLines: [UInt64: RunTapeLine], renderLines: [String: RunTapeLine]) {
        self = source
        self.callLines = callLines
        self.renderLines = renderLines
    }

    private static func lineRanges(_ data: Data) -> [Range<Int>] {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [Range<Int>] in
            guard let base = raw.baseAddress else { return [] }
            var ranges: [Range<Int>] = []
            var start = 0
            while start < raw.count {
                let end = memchr(base + start, 0x0A, raw.count - start)
                    .map { base.distance(to: UnsafeRawPointer($0)) } ?? raw.count
                if end > start { ranges.append(start..<end) }
                start = end + 1
            }
            return ranges
        }
    }

    func indexLine(_ range: Range<Int>) throws -> IndexedLine? {
        let line = try JSONDecoder().decode(IndexLine.self, from: data[range])
        guard let body = line.body else { return nil }
        let seq = line.seq
        let item: IndexedLine.Item
        switch body.kind {
        case "llm_call":
            item = .model(
                callIndex: body.callIndex,
                requestID: body.requestDigest,
                response: resolveDict(body.response).redacted,
                attribution: body.attribution,
                role: callRole(body.request)
            )
        case "tool_call":
            item = .tool(RunToolCall(
                seq: seq,
                callID: body.callID,
                tool: body.tool,
                afterCalls: body.afterCalls,
                outcome: resolveDict(body.outcome).redacted,
                effectPaths: body.effectPaths,
                unservable: body.unservable
            ))
        case "prompt_render":
            item = .render(body.renderID)
        case "cache_lookup" where body.cacheKey == RunTimeline.directiveNonceKey:
            guard case .recorded(.string(let nonce)) = resolveValue(body.cacheValue?.value) else { return nil }
            item = .directiveNonce(nonce)
        default:
            item = .other
        }
        return IndexedLine(seq: seq, item: item)
    }

    /// The record's kind fields, from Harn's nested `kind` object or a flat record.
    func payload(of range: Range<Int>) -> [String: HarnValue]? {
        guard let raw = try? JSONDecoder().decode([String: HarnValue].self, from: data[range]) else { return nil }
        return raw["kind"]?.asDict.map { raw.merging($0) { $1 } } ?? raw
    }

    func render(at range: Range<Int>) throws -> RunPromptRender? {
        guard let payload = payload(of: range), let id = payload["render_id"].flatMap(RunText.text) else { return nil }
        let spans = resolveValue(payload["spans"]).value?.asList ?? []
        return RunPromptRender(
            renderID: id,
            templateURI: payload["template_uri"].flatMap(RunText.text) ?? "",
            spans: try spans.compactMap(Self.span)
        )
    }

    func resolveDict(_ payload: HarnValue?) -> RunStored<[String: HarnValue]> {
        // Hand-written testbench fixtures inline the object itself.
        if let dict = payload?.asDict, dict["content_hash"] == nil { return .recorded(dict) }
        switch resolveValue(payload) {
        case .recorded(let value): return value.asDict.map { .recorded($0) } ?? .unreadable
        case .notRecorded: return .notRecorded
        case .fileMissing: return .fileMissing
        case .unreadable: return .unreadable
        }
    }

    func resolveDict(_ payload: IndexPayload?) -> RunStored<[String: HarnValue]> {
        resolveDict(payload?.value)
    }

    /// The request's call role, without building a stored request's whole value tree.
    func callRole(_ request: IndexPayload?) -> String? {
        guard case .dict(let dict)? = request?.value else { return nil }
        if let text = dict["text"].flatMap(RunText.text) {
            return (try? JSONDecoder().decode(RunRequestRole.self, from: Data(text.utf8)))?.role
        }
        guard let hash = dict["content_hash"].flatMap(RunText.text) else { return dict["mock_scope"].flatMap(RunText.text) }
        let stored = try? Data(contentsOf: sidecarURL.appendingPathComponent(hash, isDirectory: false))
        return stored.flatMap { try? JSONDecoder().decode(RunRequestRole.self, from: $0) }?.role
    }

    /// One Harn `TapePayload`: inline `text`, or the stored file named by `content_hash`.
    func resolveValue(_ payload: HarnValue?) -> RunStored<HarnValue> {
        guard case .dict(let dict)? = payload else { return .notRecorded }
        let bytes: Data
        if let text = dict["text"].flatMap(RunText.text) {
            bytes = Data(text.utf8)
        } else if let hash = dict["content_hash"].flatMap(RunText.text), !hash.isEmpty {
            guard let stored = try? Data(contentsOf: sidecarURL.appendingPathComponent(hash, isDirectory: false)) else {
                return .fileMissing
            }
            bytes = stored
        } else {
            return .notRecorded
        }
        return (try? JSONDecoder().decode(HarnValue.self, from: bytes)).map { .recorded($0) } ?? .unreadable
    }

    private static func span(_ value: HarnValue) throws -> RunPromptSpan? {
        guard let dict = value.asDict,
              let start = dict["output_start"]?.asInt,
              let end = dict["output_end"]?.asInt else { return nil }
        guard 0 <= start, start <= end else { throw RunRecordFlaw("a prompt span runs from byte \(start) to \(end)") }
        var chain: [RunPromptSpanFrame] = []
        var parent = dict["parent_span"]?.asDict
        while let frame = parent {
            chain.append(RunPromptSpanFrame(
                templateURI: frame["template_uri"].flatMap(RunText.text) ?? "",
                templateRevision: frame["template_revision"].flatMap(RunText.text),
                templateLine: frame["template_line"]?.asInt ?? 0
            ))
            parent = frame["parent_span"]?.asDict
        }
        return RunPromptSpan(
            templateURI: dict["template_uri"].flatMap(RunText.text) ?? "",
            templateRevision: dict["template_revision"].flatMap(RunText.text),
            templateLine: dict["template_line"]?.asInt ?? 0,
            templateCol: dict["template_col"]?.asInt ?? 0,
            outputStart: start,
            outputEnd: end,
            kind: dict["kind"].flatMap(RunText.text) ?? "text",
            boundValue: dict["bound_value"].flatMap(RunText.text),
            includeChain: chain
        )
    }
}

private struct IndexedLine: Sendable {
    enum Item: Sendable {
        case model(callIndex: Int?, requestID: String, response: RunStored<[String: HarnValue]>,
                   attribution: RunCallAttribution?, role: String?)
        case tool(RunToolCall)
        case render(String)
        case directiveNonce(String)
        case other
    }

    let seq: UInt64
    let item: Item
}

/// Disjoint-index writes from `concurrentPerform` workers.
private struct UncheckedBuffer<Element>: @unchecked Sendable {
    let buffer: UnsafeMutableBufferPointer<Element>
    init(_ buffer: UnsafeMutableBufferPointer<Element>) { self.buffer = buffer }
}

// MARK: - Index decoding (only the fields the call list needs)

// Within a format this build reads, a missing or mistyped field Harn always
// writes is a broken recording, so these decoders throw instead of reading it
// as "not recorded".

private struct IndexHeader: Decodable {
    let version: Int

    private enum CodingKeys: String, CodingKey { case type, version }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard try c.decode(String.self, forKey: .type) == "header" else { throw TestbenchTapeError.invalidHeader }
        version = try c.decode(Int.self, forKey: .version)
        guard version >= 1 else { throw TestbenchTapeError.invalidHeader }
    }
}

private struct IndexLine: Decodable {
    let seq: UInt64
    /// Nil for a line that isn't a record.
    let body: IndexBody?

    private enum CodingKeys: String, CodingKey { case type, seq, kind }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard try c.decode(String.self, forKey: .type) == "record" else {
            seq = 0
            body = nil
            return
        }
        seq = try c.decode(UInt64.self, forKey: .seq)
        // Harn nests the record kind as an object tagged by its own `kind`;
        // flat testbench records carry the tag and fields at top level.
        if (try? c.decode(String.self, forKey: .kind)) != nil {
            body = try IndexBody(from: decoder)
        } else {
            body = try c.decode(IndexBody.self, forKey: .kind)
        }
    }
}

private struct IndexBody: Decodable {
    let kind: String
    private(set) var callIndex: Int?
    private(set) var requestDigest = ""
    private(set) var response: IndexPayload?
    private(set) var request: IndexPayload?
    private(set) var attribution: RunCallAttribution?
    private(set) var callID = ""
    private(set) var tool = ""
    private(set) var afterCalls = 0
    private(set) var outcome: IndexPayload?
    private(set) var effectPaths: [String] = []
    private(set) var unservable: String?
    private(set) var renderID = ""
    private(set) var cacheKey = ""
    private(set) var cacheValue: IndexPayload?

    private enum CodingKeys: String, CodingKey {
        case kind, request, response, attribution, tool, outcome, effects, unservable
        case cacheKey = "key", cacheValue = "value"
        case callIndex = "call_index", callID = "call_id", afterCalls = "after_calls", renderID = "render_id"
        case requestDigest = "request_digest"
    }

    private struct Effect: Decodable { let path: String }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(String.self, forKey: .kind)
        // Required and optional exactly as Harn's `TapeRecordKind` declares
        // them; kinds the call list doesn't show stay unread.
        switch kind {
        case "llm_call":
            requestDigest = try c.decode(String.self, forKey: .requestDigest)
            response = try c.decode(IndexPayload.self, forKey: .response)
            request = try c.decodeIfPresent(IndexPayload.self, forKey: .request)
            callIndex = try c.decodeIfPresent(Int.self, forKey: .callIndex)
            attribution = try c.decodeIfPresent(RunCallAttribution.self, forKey: .attribution)
        case "tool_call":
            callID = try c.decode(String.self, forKey: .callID)
            tool = try c.decode(String.self, forKey: .tool)
            afterCalls = try c.decode(Int.self, forKey: .afterCalls)
            outcome = try c.decode(IndexPayload.self, forKey: .outcome)
            effectPaths = try (c.decodeIfPresent([Effect].self, forKey: .effects) ?? []).map(\.path)
            unservable = try c.decodeIfPresent(String.self, forKey: .unservable).flatMap { $0.isEmpty ? nil : $0 }
        case "prompt_render":
            renderID = try c.decode(String.self, forKey: .renderID)
        case "cache_lookup":
            cacheKey = try c.decode(String.self, forKey: .cacheKey)
            cacheValue = try c.decodeIfPresent(IndexPayload.self, forKey: .cacheValue)
        default:
            break
        }
    }
}

/// A small payload decoded as a value tree (an inline `TapePayload`, a stored-file
/// reference, or a hand-written fixture's object).
private struct IndexPayload: Decodable {
    let value: HarnValue
    init(from decoder: Decoder) throws { value = try HarnValue(from: decoder) }
}
