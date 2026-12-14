//
//  InlineCompletionReplayRecorder.swift
//  burin
//
//  Auditable per-suggestion records for inline completions (issue #774).
//
//  Full and metadata-only recording write one JSONL file under
//  `<project>/.burin/inline-completions/<session-id>/<seq>.jsonl`.
//  The central event store always records usage and decisions when a project
//  root is available, even if prompt recording is off.
//

import Foundation
import Crypto
import BurinCore

@MainActor
final class InlineCompletionReplayRecorder {
    static let shared = InlineCompletionReplayRecorder()

    /// Replay tape on-disk schema. Bumped when fields change in a way
    /// that would break older `harn run inline_completion_replay.harn`
    /// helpers — never silently mutate field semantics.
    static let tapeSchema = "burin.inline_completion.v2"

    /// Single launch of the IDE = one session id; written into each tape
    /// directory so a developer can see "this suggestion was from that
    /// editor session." Generated lazily so test harnesses can override.
    let sessionID: String
    private(set) var pendingTrustHandoffs: [PendingTrustHandoff] = []

    private var seq: Int = 0
    private let isoFormatter: ISO8601DateFormatter
    private let fileManager: FileManager
    private let eventStore: InlineCompletionEventStore?

    init(
        sessionID: String? = nil,
        fileManager: FileManager = .default,
        eventStore: InlineCompletionEventStore? = .shared
    ) {
        self.sessionID = sessionID ?? Self.makeSessionID()
        self.fileManager = fileManager
        self.eventStore = eventStore
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.isoFormatter = formatter
    }

    func recordModelUsage(provider: String, model: String, usage: InlineCompletionUsage?, contextHash: String, projectRoot: String?) {
        eventStore?.recordUsage(InlineCompletionUsageRecord(
            provider: provider, model: model, usage: usage,
            sessionID: sessionID, contextHash: contextHash, projectRoot: projectRoot
        ))
    }

    /// Record that a suggestion was just shown to the user. Returns a handle
    /// the editor coordinator passes back when the user accepts, rejects, or
    /// supersedes the suggestion. Returns nil only when there is no project
    /// root; replay-tape IO failures degrade to central usage events.
    func recordShown(
        _ event: ShownEvent,
        projectRoot: String?,
        replayMode: InlineCompletionReplayMode,
        emitToTrustGraph: Bool = InlineCompletionPolicy.trustEmitEnabled()
    ) -> Handle? {
        guard let projectRoot, !projectRoot.isEmpty else { return nil }
        seq += 1
        let recordID = UUID().uuidString
        let timestamp = isoFormatter.string(from: Date())
        let tapePath: URL? = replayMode == .off ? nil : tapeURL(projectRoot: projectRoot, seq: seq)
        if let tapePath {
            do {
                try ensureSessionDirectory(projectRoot: projectRoot)
                let entry = ShownEntry(
                    schema: Self.tapeSchema,
                    recordID: recordID,
                    sessionID: sessionID,
                    seq: seq,
                    timestamp: timestamp,
                    event: event,
                    replayMode: replayMode
                )
                try writeJSONLine(entry, to: tapePath)
            } catch {
                inlineCompletionLogger.error("Failed to write inline completion tape: \(error.localizedDescription)")
            }
        }
        eventStore?.recordShown(InlineCompletionShownRecord(
            event: event,
            recordID: recordID,
            sessionID: sessionID,
            timestamp: timestamp,
            projectRoot: projectRoot,
            tapePath: tapePath,
            replayMode: replayMode
        ))
        return Handle(
            recordID: recordID,
            sessionID: sessionID,
            seq: seq,
            tapePath: tapePath,
            projectRoot: projectRoot,
            timestamp: timestamp,
            event: event,
            replayMode: replayMode,
            emitToTrustGraph: emitToTrustGraph
        )
    }

    /// Append a decision to an existing tape and, when the trust-graph
    /// surface is active, queue the decision for forwarding to Harn.
    func recordDecision(
        _ handle: Handle,
        decision: Decision,
        decisionLatencyMs: Double,
        emitToTrustGraph: Bool
    ) {
        let entry = DecisionEntry(
            schema: Self.tapeSchema,
            event: "decision",
            recordID: handle.recordID,
            decision: decision.rawValue,
            timestamp: isoFormatter.string(from: Date()),
            decisionLatencyMs: decisionLatencyMs
        )
        if let tapePath = handle.tapePath {
            do {
                try appendJSONLine(entry, to: tapePath)
            } catch {
                inlineCompletionLogger.error("Failed to append decision to tape: \(error.localizedDescription)")
            }
        }
        eventStore?.recordDecision(
            handle: handle,
            decision: decision,
            decisionLatencyMs: decisionLatencyMs,
            timestamp: entry.timestamp
        )
        if emitToTrustGraph, decision != .superseded {
            pendingTrustHandoffs.append(
                PendingTrustHandoff(
                    handle: handle,
                    decision: decision,
                    decisionLatencyMs: decisionLatencyMs
                )
            )
        }
    }

    /// Drain queued handoffs (called by the trust-graph syncer after the
    /// Harn helper has acknowledged them, so they aren't re-emitted).
    func consumePendingTrustHandoffs() -> [PendingTrustHandoff] {
        let drained = pendingTrustHandoffs
        pendingTrustHandoffs.removeAll()
        return drained
    }

    /// Append a `trust_emitted` marker so a tape inspector can see that
    /// the trust graph was successfully updated.
    func markTrustEmitted(_ handles: [PendingTrustHandoff]) {
        let timestamp = isoFormatter.string(from: Date())
        for handoff in handles {
            guard let tapePath = handoff.handle.tapePath else { continue }
            let entry = TrustEmittedEntry(
                schema: Self.tapeSchema,
                event: "trust_emitted",
                recordID: handoff.handle.recordID,
                timestamp: timestamp
            )
            do {
                try appendJSONLine(entry, to: tapePath)
            } catch {
                inlineCompletionLogger.error("Failed to append trust marker: \(error.localizedDescription)")
            }
        }
    }

    /// Resolve the directory `harn-scripts/inline_completion_trust.harn`
    /// expects to scan. Useful for the syncer.
    func sessionDirectory(projectRoot: String) -> URL {
        URL(fileURLWithPath: projectRoot)
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent("inline-completions", isDirectory: true)
            .appendingPathComponent(sessionID, isDirectory: true)
    }

    nonisolated static func contextHash(prefix: String, suffix: String, modelID: String, language: String) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(prefix.utf8))
        hasher.update(data: Data([0]))
        hasher.update(data: Data(suffix.utf8))
        hasher.update(data: Data([0]))
        hasher.update(data: Data(modelID.utf8))
        hasher.update(data: Data([0]))
        hasher.update(data: Data(language.utf8))
        return hasher.finalize().hexEncodedString()
    }

    private static func makeSessionID() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let stamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        return "\(stamp)-\(UUID().uuidString.prefix(8))"
    }

    /// Route through the `.burin/` owner rather than `createDirectory` on a
    /// hand-built path: `withIntermediateDirectories` would otherwise create
    /// `.burin` itself with the default umask, leaving the project's session
    /// state world-readable (#5747).
    private func ensureSessionDirectory(projectRoot: String) throws {
        try BurinGitignoreManager.ensureProjectBurinSubdirectory(
            projectRoot: projectRoot,
            relativePath: "inline-completions/\(sessionID)"
        )
    }

    private func tapeURL(projectRoot: String, seq: Int) -> URL {
        sessionDirectory(projectRoot: projectRoot)
            .appendingPathComponent("\(seq).jsonl", isDirectory: false)
    }

    private func writeJSONLine<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try Self.jsonEncoder.encode(value)
        var line = data
        line.append(0x0A)
        try line.write(to: url, options: .atomic)
    }

    private func appendJSONLine<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try Self.jsonEncoder.encode(value)
        var line = data
        line.append(0x0A)
        if fileManager.fileExists(atPath: url.path) {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
        } else {
            try line.write(to: url, options: .atomic)
        }
    }

    private static let jsonEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()
}

extension InlineCompletionReplayRecorder {
    struct Handle: Equatable {
        let recordID: String
        let sessionID: String
        let seq: Int
        let tapePath: URL?
        let projectRoot: String?
        let timestamp: String
        let event: ShownEvent
        let replayMode: InlineCompletionReplayMode
        let emitToTrustGraph: Bool
    }

    struct PendingTrustHandoff: Equatable {
        let handle: Handle
        let decision: Decision
        let decisionLatencyMs: Double
    }

    enum CompletionKind: String, Codable, Equatable {
        case ghostText = "ghost_text"
        case nextEdit = "next_edit"
    }

    struct ReplacementRange: Codable, Equatable {
        let location: Int
        let length: Int

        init(_ range: NSRange) {
            self.location = range.location
            self.length = range.length
        }
    }

    enum Decision: String, Codable, Equatable {
        case accepted
        case rejected
        case superseded
        case timedOut = "timed_out"
        case dismissed
    }

    struct ShownEvent: Equatable {
        let language: String
        let filePath: String
        let cursorOffset: Int
        let provider: String
        let modelID: String
        let local: Bool
        let prefix: String
        let suffix: String
        let suggestion: String
        let cached: Bool
        let timedOut: Bool
        let latencyMs: Double
        let usage: InlineCompletionUsage
        var costUSD: Double? { usage.completeCostUSD }
        let completionKind: CompletionKind
        let chainID: String?
        let candidateIndex: Int?
        let replacementRange: ReplacementRange?
        let originalText: String?

        var contextHash: String {
            InlineCompletionReplayRecorder.contextHash(
                prefix: prefix,
                suffix: suffix,
                modelID: modelID,
                language: language
            )
        }

        init(
            language: String,
            filePath: String,
            cursorOffset: Int,
            provider: String,
            modelID: String,
            local: Bool,
            prefix: String,
            suffix: String,
            suggestion: String,
            cached: Bool,
            timedOut: Bool,
            latencyMs: Double,
            usage: InlineCompletionUsage,
            completionKind: CompletionKind = .ghostText,
            chainID: String? = nil,
            candidateIndex: Int? = nil,
            replacementRange: NSRange? = nil,
            originalText: String? = nil
        ) {
            self.language = language
            self.filePath = filePath
            self.cursorOffset = cursorOffset
            self.provider = provider
            self.modelID = modelID
            self.local = local
            self.prefix = prefix
            self.suffix = suffix
            self.suggestion = suggestion
            self.cached = cached
            self.timedOut = timedOut
            self.latencyMs = latencyMs
            self.usage = usage
            self.completionKind = completionKind
            self.chainID = chainID
            self.candidateIndex = candidateIndex
            self.replacementRange = replacementRange.map(ReplacementRange.init)
            self.originalText = originalText
        }
    }
}

// MARK: - Tape on-disk schema

private struct ShownEntry: Encodable {
    let schema: String
    let event = "shown"
    let recordID: String
    let sessionID: String
    let seq: Int
    let timestamp: String
    let language: String
    let filePath: String
    let cursorOffset: Int
    let provider: String
    let modelID: String
    let local: Bool
    let contextHash: String
    let cached: Bool
    let timedOut: Bool
    let latencyMs: Double
    let costUSD: Double?
    let usage: InlineCompletionUsage
    let completionKind: InlineCompletionReplayRecorder.CompletionKind
    let chainID: String?
    let candidateIndex: Int?
    let replacementRange: InlineCompletionReplayRecorder.ReplacementRange?
    let originalText: String?
    let suggestion: String
    let prompt: PromptSlice?

    init(
        schema: String,
        recordID: String,
        sessionID: String,
        seq: Int,
        timestamp: String,
        event: InlineCompletionReplayRecorder.ShownEvent,
        replayMode: InlineCompletionReplayMode
    ) {
        self.schema = schema
        self.recordID = recordID
        self.sessionID = sessionID
        self.seq = seq
        self.timestamp = timestamp
        self.language = event.language
        self.filePath = event.filePath
        self.cursorOffset = event.cursorOffset
        self.provider = event.provider
        self.modelID = event.modelID
        self.local = event.local
        self.contextHash = event.contextHash
        self.cached = event.cached
        self.timedOut = event.timedOut
        self.latencyMs = event.latencyMs
        self.costUSD = event.costUSD
        self.usage = event.usage
        self.completionKind = event.completionKind
        self.chainID = event.chainID
        self.candidateIndex = event.candidateIndex
        self.replacementRange = event.replacementRange
        self.originalText = event.originalText
        self.suggestion = event.suggestion
        self.prompt = replayMode == .full ? PromptSlice(prefix: event.prefix, suffix: event.suffix) : nil
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schema, event, recordID, sessionID, seq, timestamp, language, filePath, cursorOffset, provider,
            modelID, local, contextHash, cached, timedOut, latencyMs, costUSD, completionKind, chainID,
            candidateIndex, replacementRange, originalText, suggestion, prompt, usage
    }
}

private struct PromptSlice: Encodable {
    let prefix: String
    let suffix: String
}

private struct DecisionEntry: Encodable {
    let schema: String
    let event: String
    let recordID: String
    let decision: String
    let timestamp: String
    let decisionLatencyMs: Double

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schema, event, recordID, decision, timestamp, decisionLatencyMs
    }
}

private struct TrustEmittedEntry: Encodable {
    let schema: String
    let event: String
    let recordID: String
    let timestamp: String

    enum CodingKeys: String, SnakeCaseCodingKey { case schema, event, recordID, timestamp }
}

private let inlineCompletionLogger = BurinLogger(subsystem: "com.burin.code", category: "InlineCompletionTape")
