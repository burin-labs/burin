//
//  StudioReplay.swift
//  BurinApp
//
//  Agent Studio F3/F4: replay a recorded run with staged prompt edits and
//  compare the result with the original. The headless binary's branch mode
//  does the replay (`burin headless agent --branch-from`); Harn decides which
//  calls come from the recording and refuses when the run stops matching it.
//  This file owns the IDE side of that contract: the run directory files, the
//  prompt-edits JSON, and what the result file means.
//

import BurinCore
import Foundation

/// `studio-run.json` beside a run's `run.tape`: written by `--record-tape`.
struct StudioRunFile: Decodable, Equatable {
    static let fileName = "studio-run.json"
    static let resultFileName = "studio-result.json"

    let task: String
    let model: String?
    let mode: String
    /// Whether the run saved the starting files a replay restores.
    let hasWorkspaceSeed: Bool
    let branchedFrom: String?

    private enum CodingKeys: String, CodingKey {
        case schema, task, model, mode, workspace
        case branchedFrom = "branched_from"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let schema = try c.decode(String.self, forKey: .schema)
        guard schema == "burin.studio_run.v1" else {
            throw DecodingError.dataCorruptedError(forKey: .schema, in: c, debugDescription: "unsupported \(schema)")
        }
        task = try c.decode(String.self, forKey: .task)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        mode = try c.decode(String.self, forKey: .mode)
        hasWorkspaceSeed = (try? c.decodeNil(forKey: .workspace)) == false
        branchedFrom = try c.decodeIfPresent(String.self, forKey: .branchedFrom)
    }

    /// The Studio run file of the run whose tape is at `tapePath`, if it has one.
    static func load(tapePath: String) -> StudioRunFile? {
        let url = URL(fileURLWithPath: tapePath).deletingLastPathComponent().appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(StudioRunFile.self, from: data)
    }
}

// MARK: - Prompt edits

/// Why staged edits can't be replayed; the words are shown as is.
struct StudioReplayRefusal: Error, Equatable {
    let message: String
}

/// One element of Harn's `PromptSourceEdit` array; the wire keys are snake_case.
private struct SourceEdit: Encodable {
    let templateURI: String
    let templateRevision: String
    let line: Int
    let column: Int
    let original: String
    let replacement: String
    let activation = "origin"

    private enum CodingKeys: String, CodingKey {
        case templateURI = "template_uri"
        case templateRevision = "template_revision"
        case line, column, original, replacement, activation
    }
}

extension PromptChangeSet {
    /// Harn's `PromptSourceEdit` array for `--prompt-edits`: each edit replaces
    /// one whole recorded text span, found by file, revision and recorded
    /// position, from the run's start. Refuses edits Harn could not place.
    func branchEditsJSON() throws -> Data {
        guard !isEmpty else { throw StudioReplayRefusal(message: String(localized: "Stage a prompt edit to replay.")) }
        let ordered = edits.values.sorted {
            ($0.templateURI, $0.templateLine, $0.templateColumn) < ($1.templateURI, $1.templateLine, $1.templateColumn)
        }
        let payload = try ordered.map { edit -> SourceEdit in
            let name = RunFragmentProvenance.displayName(edit.templateURI)
            guard let revision = edit.templateRevision, !revision.isEmpty, edit.templateLine > 0, edit.templateColumn > 0 else {
                throw StudioReplayRefusal(message: String(localized:
                    "The recording doesn't say exactly where the edited text in \(name) is, so it can't be replayed. Keep still works."))
            }
            guard edit.spanBytes == nil || edit.spanBytes == edit.original.utf8.count else {
                throw StudioReplayRefusal(message: String(localized:
                    "An edit in \(name) covers only part of a recorded passage, so it can't be replayed. Keep still works."))
            }
            guard !edit.replacement.contains("{{"), !edit.replacement.contains("}}") else {
                throw StudioReplayRefusal(message: String(localized:
                    "An edit in \(name) adds template braces, which a replay can't apply. Remove {{ or }} to replay it."))
            }
            return SourceEdit(
                templateURI: edit.templateURI, templateRevision: revision, line: edit.templateLine,
                column: edit.templateColumn, original: edit.original, replacement: edit.replacement
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(payload)
    }
}

// MARK: - Result

/// How a Studio run's check ended, in the engine's snake_case words.
enum StudioCheckStatus: String, Decodable {
    case passed, failed, unstartable
    case timedOut = "timed_out"
}

/// `studio-result.json`, written when a Studio run closes: Burin's plan, Harn's
/// branch report, and the result of the run's check. Read only; the IDE never writes it back.
struct StudioRunResult: Decodable, Equatable {
    static let schema = "burin.studio_result.v1"

    struct Planned: Decodable, Equatable {
        let liveAfterCalls: Int
        let firstLiveCall: Int
        let plannedFromEdits: Bool
    }

    struct Divergence: Decodable, Equatable {
        let call: Int
        let what: String
        let detail: String
    }

    struct Branch: Decodable, Equatable {
        let liveAfterCalls: Int
        let servedCalls: Int
        let servedToolCalls: Int
        let appliedFileEffects: Int
        let servedReads: Int
        let liveCalls: Int
        let externalStateWrites: [String]
        let divergence: Divergence?
    }

    /// The run's check command, run in its workspace after the agent stopped.
    struct Check: Decodable, Equatable {
        let command: String
        let status: StudioCheckStatus
        let exitCode: Int?
        let checkMs: Int
        let outputTail: String
    }

    /// `message` is for people; `diagnostic` is Harn's own text.
    struct ReplayRefusal: Decodable, Equatable {
        let message: String
        let diagnostic: String
    }

    let tape: String?
    let recordingError: String?
    let planned: Planned?
    let branch: Branch?
    let check: Check?
    /// The same check on the untouched project before a recording started.
    let checkBefore: Check?
    /// Why there is no check: `no_check` or `diverged`.
    let unchecked: String?
    /// The engine's plain message when the replay could not run its commands.
    let replayRefusal: ReplayRefusal?
    let wallMs: Int?
    /// The run's priced total; nil when a call was unpriced.
    let costUSD: Double?

    private enum CodingKeys: String, CodingKey {
        case schema, tape, recordingError, planned, branch, check, checkBefore, unchecked, replayRefusal, wallMs
        case costUSD = "costUsd"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let schema = try c.decode(String.self, forKey: .schema)
        guard schema == Self.schema else {
            throw DecodingError.dataCorruptedError(forKey: .schema, in: c, debugDescription: "unsupported \(schema)")
        }
        tape = try c.decodeIfPresent(String.self, forKey: .tape)
        recordingError = try c.decodeIfPresent(String.self, forKey: .recordingError)
        planned = try c.decodeIfPresent(Planned.self, forKey: .planned)
        branch = try c.decodeIfPresent(Branch.self, forKey: .branch)
        check = try c.decodeIfPresent(Check.self, forKey: .check)
        checkBefore = try c.decodeIfPresent(Check.self, forKey: .checkBefore)
        unchecked = try c.decodeIfPresent(String.self, forKey: .unchecked)
        replayRefusal = try c.decodeIfPresent(ReplayRefusal.self, forKey: .replayRefusal)
        wallMs = try c.decodeIfPresent(Int.self, forKey: .wallMs)
        costUSD = try c.decodeIfPresent(Double.self, forKey: .costUSD)
    }

    /// The result file beside the run whose tape is at `tapePath`, if it has one.
    static func load(tapePath: String) -> StudioRunResult? {
        let url = URL(fileURLWithPath: tapePath).deletingLastPathComponent()
            .appendingPathComponent(StudioRunFile.resultFileName)
        return (try? Data(contentsOf: url)).flatMap { try? decode($0) }
    }

    static func decode(_ data: Data) throws -> StudioRunResult {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(StudioRunResult.self, from: data)
    }
}

/// How a replay ended, in the product's words. Only `.finished` is a run to
/// compare as a success; everything else says why.
enum StudioReplayOutcome: Equatable {
    /// The replay ran; calls after `liveAfterCalls` ran live.
    case finished(liveAfterCalls: Int)
    /// Harn stopped the replay because the run stopped matching the recording.
    case diverged(StudioRunResult.Divergence)
    case failed(String)
    case stopped

    /// Read the branch's result file and exit status. A missing branch report
    /// or a failed exit is never a success, and a divergence wins over a zero exit.
    static func classify(result: StudioRunResult?, exitCode: Int32, stopped: Bool, output: String) -> StudioReplayOutcome {
        if stopped { return .stopped }
        if let divergence = result?.branch?.divergence { return .diverged(divergence) }
        // Its commands never ran, so the run says nothing about the edit.
        if let refusal = result?.replayRefusal { return .failed(refusal.message) }
        if let error = result?.recordingError, !error.isEmpty {
            return .failed(String(localized: "The replay couldn't save its recording: \(error)"))
        }
        guard let branch = result?.branch else {
            return .failed(failureText(output) ?? String(localized: "The replay ended without reporting what it replayed."))
        }
        guard exitCode == 0 else {
            return .failed(failureText(output) ?? String(localized: "The replay ended with exit status \(Int(exitCode))."))
        }
        return .finished(liveAfterCalls: branch.liveAfterCalls)
    }

    /// The headless envelope's error, or the output's last line.
    static func failureText(_ output: String) -> String? {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = trimmed.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in ["error", "message", "end_reason"] {
                if let text = object[key] as? String, !text.isEmpty { return text }
                if let nested = object[key] as? [String: Any], let text = nested["message"] as? String { return text }
            }
        }
        return trimmed.split(separator: "\n").last.map(String.init).flatMap { $0.isEmpty ? nil : $0 }
    }
}

// MARK: - Compare

/// The original run beside its replay, call by call.
struct StudioRunComparison: Equatable {
    enum Source: Equatable {
        /// Served from the original recording and checked against it.
        case replayed
        case live
        /// The replay never reached this call.
        case notRun
        /// The replay ran this call but left no branch report saying how.
        case unknown
    }

    struct Call: Identifiable, Equatable {
        var id: Int { index }
        let index: Int
        let source: Source
        /// The branch call's position on the opened timeline, to select it.
        let branchSeq: UInt64?
        let original: String?
        let replay: String?
        var changed: Bool { source == .live && original != replay }
    }

    struct Run: Equatable {
        let calls: Int
        let toolCalls: Int
        let inputTokens: Int?
        let outputTokens: Int?
        let costUSD: Double?
        let wallMs: Int?
        let check: StudioRunResult.Check?
        /// Why the run has no check result, from its result file.
        let unchecked: String?
        let files: [String]
        let ending: String
    }

    let original: Run
    let replay: Run
    let calls: [Call]

    /// Whether Harn's branch report says which calls came from the recording.
    var sourcesKnown: Bool { !calls.contains { $0.source == .unknown } }

    static func build(original: RunTimeline, replay: RunTimeline, originalResult: StudioRunResult? = nil,
                      result: StudioRunResult?, outcome: StudioReplayOutcome) -> Self {
        let served = result?.branch?.servedCalls
        let count = max(original.modelCalls.count, replay.modelCalls.count)
        let calls = (0..<count).map { offset -> Call in
            let before = original.modelCalls[safe: offset]
            let after = replay.modelCalls[safe: offset]
            let source: Source = switch (after, served) {
            case (nil, _): .notRun
            case (_, nil): .unknown
            case (_, let served?): offset < served ? .replayed : .live
            }
            return Call(index: offset + 1, source: source, branchSeq: after?.seq,
                        original: before.map(digest), replay: after.map(digest))
        }
        return StudioRunComparison(
            original: run(original, result: originalResult, ending: nil),
            replay: run(replay, result: result, ending: outcome.endingWords),
            calls: calls
        )
    }

    /// What a call answered: its text, or the tools it called.
    static func digest(_ call: RunModelCallSummary) -> String {
        let text = call.responseText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tools = call.responseToolCalls.compactMap { tool -> String? in
            let dict = tool.asDict
            return (dict?["name"] ?? (dict?["function"]?.asDict?["name"])).flatMap(RunText.text)
        }
        let called = tools.isEmpty ? "" : String(localized: "Called \(tools.map(RunToolTitle.title(for:)).joined(separator: ", "))")
        return [text, called].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// The result file's totals win over sums of the recorded calls: they are
    /// the run's own report, including calls the tape left unpriced.
    private static func run(_ timeline: RunTimeline, result: StudioRunResult?, ending: String?) -> Run {
        let calls = timeline.modelCalls
        func total(_ value: (RunModelCallSummary) -> Int?) -> Int? {
            let values = calls.compactMap(value)
            return values.isEmpty ? nil : values.reduce(0, +)
        }
        let costs = calls.compactMap { $0.response.value?["cost_usd"]?.asDouble }
        let files = Set(timeline.toolCalls.flatMap(\.effectPaths)).map(RunFragmentProvenance.displayName).sorted()
        let last = calls.last.flatMap { RunStopReason.words($0.stopReason) }
        let recorded = timeline.isIncomplete
            ? String(localized: "Recording ends partway")
            : last ?? String(localized: "Ended")
        return Run(calls: calls.count, toolCalls: timeline.toolCalls.count,
                   inputTokens: total(\.inputTokens), outputTokens: total(\.outputTokens),
                   costUSD: result?.costUSD ?? (costs.isEmpty ? nil : costs.reduce(0, +)),
                   wallMs: result?.wallMs, check: result?.check, unchecked: result?.unchecked,
                   files: files, ending: ending ?? recorded)
    }
}

extension StudioReplayOutcome {
    /// The replay column's ending, when the outcome says more than its last call.
    var endingWords: String? {
        switch self {
        case .finished: return nil
        case .diverged(let divergence): return String(localized: "Stopped at call \(divergence.call): no longer matched the recording")
        case .failed: return String(localized: "Failed")
        case .stopped: return String(localized: "Stopped by you")
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

private extension HarnValue {
    var asDouble: Double? {
        switch self {
        case .int(let value): return Double(value)
        case .float(let value): return value
        default: return nil
        }
    }
}

// MARK: - Check words

enum StudioCheckWords {
    /// The check result in the product's words; a missing one never reads as a pass.
    static func words(_ check: StudioRunResult.Check?, unchecked: String?) -> String {
        guard let check else {
            switch unchecked {
            case "no_check": return String(localized: "No check")
            case "diverged": return String(localized: "Not checked: stopped matching the recording")
            default: return String(localized: "Not checked")
            }
        }
        switch check.status {
        case .passed: return String(localized: "Passed")
        case .failed:
            return check.exitCode.map { String(localized: "Failed (exit \($0))") } ?? String(localized: "Failed")
        case .timedOut: return String(localized: "Check timed out")
        case .unstartable: return String(localized: "Check couldn't run")
        }
    }

    static func duration(_ milliseconds: Int?) -> String {
        guard let milliseconds else { return "–" }
        let seconds = Double(milliseconds) / 1000
        return seconds < 60
            ? String(format: "%.1fs", seconds)
            : String(format: "%dm %02ds", Int(seconds) / 60, Int(seconds) % 60)
    }

    static func cost(_ value: Double?) -> String {
        value.map { String(format: "$%.4f", $0) } ?? "–"
    }
}

extension ModelRegistry {
    /// The catalog's name for a recorded model id, or the id when the catalog doesn't know it.
    func modelName(id: String) -> String {
        allModels.first { $0.id == id }?.name ?? id
    }
}

extension StudioRunResult {
    /// A check that passed before the agent worked can't show the task was done.
    var checkPassedBefore: Bool { checkBefore?.status == .passed }

    static let checkPassedBeforeText = String(
        localized: "This check already passes before the agent works, so it can't show the task was done.")
}

extension StudioCheckWords {
    /// A run in one line: its check, cost, wall time and tool calls.
    static func summary(_ run: StudioRunComparison.Run) -> String {
        [words(run.check, unchecked: run.unchecked), cost(run.costUSD), duration(run.wallMs),
         String(localized: "\(run.toolCalls) tool calls")].metadataJoined()
    }

    /// A run's title: the first sentence of its task, so a long task never fills a row.
    static func title(task: String?) -> String? {
        guard let task = task?.trimmingCharacters(in: .whitespacesAndNewlines), !task.isEmpty else { return nil }
        let line = task.prefix { $0 != "\n" }
        guard let end = line.range(of: ". ") else { return String(line) }
        return String(line[..<end.lowerBound]) + "."
    }
}

/// Two answers as one unified diff, line by line.
enum StudioAnswerDiff {
    enum Kind: Equatable {
        case same
        case removed
        case added
    }

    struct Line: Identifiable, Equatable {
        let id: Int
        let kind: Kind
        let text: String
    }

    static func lines(original: String, replay: String) -> [Line] {
        let before = original.components(separatedBy: "\n")
        let after = replay.components(separatedBy: "\n")
        var removed = Set<Int>()
        var added = Set<Int>()
        for change in after.difference(from: before) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): added.insert(offset)
            }
        }
        var out: [(Kind, String)] = []
        var old = 0
        var new = 0
        while old < before.count || new < after.count {
            if old < before.count, removed.contains(old) {
                out.append((.removed, before[old]))
                old += 1
            } else if new < after.count, added.contains(new) {
                out.append((.added, after[new]))
                new += 1
            } else {
                out.append((.same, after[new]))
                old += 1
                new += 1
            }
        }
        return out.enumerated().map { Line(id: $0.offset, kind: $0.element.0, text: $0.element.1) }
    }
}
