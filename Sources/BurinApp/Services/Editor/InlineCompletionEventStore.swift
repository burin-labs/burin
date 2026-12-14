//
//  InlineCompletionEventStore.swift
//  burin
//
//  Central durable completion telemetry. The replay tape is optimized for
//  reproducing a suggestion; this store is optimized for cost, governance, and
//  TUI reporting across inline suggestions and deterministic next edits.
//

import Foundation
import Crypto
import BurinCore

@MainActor
final class InlineCompletionEventStore {
    static let shared = InlineCompletionEventStore()

    nonisolated static let eventSchema = "harn.completion.event.v1"
    nonisolated static let contextSchema = "harn.completion.context.v1"
    nonisolated static let proposalSchema = "harn.completion.proposal.v1"
    nonisolated static let usageSchema = "harn.completion.usage.v1"
    nonisolated static let policySchema = "harn.completion.policy.v1"

    private let fileManager: FileManager
    private let logger = BurinLogger(subsystem: "com.burin.code", category: "InlineCompletionEvents")

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    func recordShown(_ record: InlineCompletionShownRecord) {
        guard let projectRoot = record.projectRoot, !projectRoot.isEmpty else { return }
        let event = record.event
        let usage = CompletionUsage(
            provider: event.provider,
            modelID: event.modelID,
            usage: event.usage
        )
        let line = CompletionEventLine.shown(
            record: record,
            usage: usage
        )
        appendLine(line, to: eventsURL(projectRoot: projectRoot), projectRoot: projectRoot)
    }

    func recordUsage(_ record: InlineCompletionUsageRecord) {
        guard let projectRoot = record.projectRoot, !projectRoot.isEmpty else { return }
        appendLine(
            UsageRecordLine(
                provider: record.provider, model: record.model, sessionID: record.sessionID,
                contextHash: record.contextHash, usage: record.usage
            ),
            to: usageURL(projectRoot: projectRoot),
            projectRoot: projectRoot
        )
    }

    func recordDecision(
        handle: InlineCompletionReplayRecorder.Handle,
        decision: InlineCompletionReplayRecorder.Decision,
        decisionLatencyMs: Double,
        timestamp: String
    ) {
        guard let projectRoot = handle.projectRoot, !projectRoot.isEmpty else { return }
        let line = CompletionEventLine.decision(
            handle: handle,
            decision: decision,
            decisionLatencyMs: decisionLatencyMs,
            timestamp: timestamp
        )
        appendLine(line, to: eventsURL(projectRoot: projectRoot), projectRoot: projectRoot)
    }

    func eventsURL(projectRoot: String) -> URL {
        URL(fileURLWithPath: projectRoot)
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent("completions", isDirectory: true)
            .appendingPathComponent("events.ndjson", isDirectory: false)
    }

    private func usageURL(projectRoot: String) -> URL {
        URL(fileURLWithPath: projectRoot)
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent("usage.ndjson", isDirectory: false)
    }

    private func appendLine<T: Encodable>(_ value: T, to url: URL, projectRoot: String) {
        do {
            try BurinGitignoreManager.ensureProjectBurinDirectory(projectRoot: projectRoot)
            try fileManager.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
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
        } catch {
            logger.error("Failed to append inline completion event: \(error.localizedDescription)")
        }
    }

    private static let jsonEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()
}

struct InlineCompletionUsageRecord {
    let provider: String
    let model: String
    let usage: InlineCompletionUsage?
    let sessionID: String
    let contextHash: String
    let projectRoot: String?
}

struct InlineCompletionShownRecord {
    let event: InlineCompletionReplayRecorder.ShownEvent
    let recordID: String
    let sessionID: String
    let timestamp: String
    let projectRoot: String?
    let tapePath: URL?
    let replayMode: InlineCompletionReplayMode
}

private struct CompletionEventLine: Encodable {
    let schema = InlineCompletionEventStore.eventSchema
    let event: String
    let id: String
    let recordID: String
    let shownEventID: String?
    let sessionID: String
    let timestamp: String
    let surface = "editor"
    let completionKind: HarnCompletionKind
    let provider: String
    let modelID: String
    let local: Bool
    let contextHash: String
    let proposal: CompletionProposal?
    let context: CompletionContext?
    let usage: CompletionUsage?
    let costUSD: Double?
    let latencyMs: Double?
    let cached: Bool?
    let timedOut: Bool?
    let governance: CompletionGovernance?
    let tapePath: String?
    let promptHash: String?
    let promptChars: Int?
    let decision: String?
    let accepted: Bool?
    let decisionLatencyMs: Double?
    let metadata: Metadata

    static func shown(record: InlineCompletionShownRecord, usage: CompletionUsage) -> Self {
        let event = record.event
        let harnKind = HarnCompletionKind(event.completionKind)
        let promptHash = record.replayMode == .metadataOnly ? hashPrompt(prefix: event.prefix, suffix: event.suffix) : nil
        let promptChars = record.replayMode == .metadataOnly ? event.prefix.count + event.suffix.count : nil
        return Self(
            event: "shown",
            id: eventID(prefix: "shown", recordID: record.recordID, timestamp: record.timestamp),
            recordID: record.recordID,
            shownEventID: nil,
            sessionID: record.sessionID,
            timestamp: record.timestamp,
            completionKind: harnKind,
            provider: event.provider,
            modelID: event.modelID,
            local: event.local,
            contextHash: prefixedContextHash(event.contextHash),
            proposal: CompletionProposal(
                event: event,
                kind: harnKind,
                recordID: record.recordID,
                replayMode: record.replayMode
            ),
            context: CompletionContext(event: event, replayMode: record.replayMode),
            usage: usage,
            costUSD: event.costUSD,
            latencyMs: event.latencyMs,
            cached: event.cached,
            timedOut: event.timedOut,
            governance: CompletionGovernance(replayMode: record.replayMode),
            tapePath: record.tapePath?.path,
            promptHash: promptHash,
            promptChars: promptChars,
            decision: nil,
            accepted: nil,
            decisionLatencyMs: nil,
            metadata: Metadata(event: event)
        )
    }

    static func decision(
        handle: InlineCompletionReplayRecorder.Handle,
        decision: InlineCompletionReplayRecorder.Decision,
        decisionLatencyMs: Double,
        timestamp: String
    ) -> Self {
        let shownID = eventID(
            prefix: "shown",
            recordID: handle.recordID,
            timestamp: handle.timestamp
        )
        let normalizedDecision = decision.harnDecision
        return Self(
            event: "decision",
            id: eventID(prefix: "decision", recordID: "\(handle.recordID):\(normalizedDecision)", timestamp: timestamp),
            recordID: handle.recordID,
            shownEventID: shownID,
            sessionID: handle.sessionID,
            timestamp: timestamp,
            completionKind: HarnCompletionKind(handle.event.completionKind),
            provider: handle.event.provider,
            modelID: handle.event.modelID,
            local: handle.event.local,
            contextHash: prefixedContextHash(handle.event.contextHash),
            proposal: nil,
            context: nil,
            usage: nil,
            costUSD: handle.event.costUSD,
            latencyMs: nil,
            cached: nil,
            timedOut: nil,
            governance: nil,
            tapePath: handle.tapePath?.path,
            promptHash: nil,
            promptChars: nil,
            decision: normalizedDecision,
            accepted: normalizedDecision == "accepted",
            decisionLatencyMs: decisionLatencyMs,
            metadata: Metadata(event: handle.event)
        )
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schema, event, id, recordID, shownEventID, sessionID, timestamp, surface, completionKind,
            provider, modelID, local, contextHash, proposal, context, usage, costUSD, latencyMs, cached,
            timedOut, governance, tapePath, promptHash, promptChars, decision, accepted, decisionLatencyMs,
            metadata
    }
}

private enum HarnCompletionKind: String, Encodable {
    case inlineInsert = "inline_insert"
    case nextEdit = "next_edit"

    init(_ kind: InlineCompletionReplayRecorder.CompletionKind) {
        switch kind {
        case .ghostText:
            self = .inlineInsert
        case .nextEdit:
            self = .nextEdit
        }
    }
}

private struct CompletionProposal: Encodable {
    let schema = InlineCompletionEventStore.proposalSchema
    let id: String
    let kind: HarnCompletionKind
    let provider: String
    let modelID: String
    let local: Bool
    let filePath: String
    let cursorOffset: Int
    let insertText: String
    let textRecorded: Bool
    let replacementRange: InlineCompletionReplayRecorder.ReplacementRange?
    let originalText: String?
    let metadata: Metadata

    init(
        event: InlineCompletionReplayRecorder.ShownEvent,
        kind: HarnCompletionKind,
        recordID: String,
        replayMode: InlineCompletionReplayMode
    ) {
        let textRecorded = replayMode == .full
        self.id = recordID
        self.kind = kind
        self.provider = event.provider
        self.modelID = event.modelID
        self.local = event.local
        self.filePath = event.filePath
        self.cursorOffset = event.cursorOffset
        self.insertText = textRecorded ? event.suggestion : ""
        self.textRecorded = textRecorded
        self.replacementRange = event.replacementRange
        self.originalText = textRecorded ? event.originalText : nil
        self.metadata = Metadata(event: event)
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schema, id, kind, provider, modelID, local, filePath, cursorOffset, insertText, textRecorded,
            replacementRange, originalText, metadata
    }
}

private struct CompletionContext: Encodable {
    let schema = InlineCompletionEventStore.contextSchema
    let surface = "editor"
    let filePath: String
    let language: String
    let triggerKind: String
    let cursor: Cursor
    let selectionCount = 1
    let prefix: String
    let suffix: String
    let symbols: [String]
    let diagnostics: [String]
    let intellisense: [String: String]
    let codebaseContext: [String]
    let metadata: Metadata

    init(event: InlineCompletionReplayRecorder.ShownEvent, replayMode: InlineCompletionReplayMode) {
        self.filePath = event.filePath
        self.language = event.language
        self.triggerKind = event.completionKind == .nextEdit ? "edit_chain" : "automatic"
        self.cursor = Cursor(offset: event.cursorOffset)
        self.prefix = replayMode == .full ? event.prefix : ""
        self.suffix = replayMode == .full ? event.suffix : ""
        self.symbols = []
        self.diagnostics = []
        self.intellisense = [:]
        self.codebaseContext = []
        self.metadata = Metadata(event: event)
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schema, surface, filePath, language, triggerKind, cursor, selectionCount, prefix, suffix,
            symbols, diagnostics, intellisense, codebaseContext, metadata
    }

    struct Cursor: Encodable {
        let offset: Int
    }
}

private struct CompletionUsage: Encodable {
    let schema = InlineCompletionEventStore.usageSchema
    let provider: String
    let modelID: String
    let inputTokens: Int
    let outputTokens: Int
    let cacheReadTokens: Int
    let cacheWriteTokens: Int
    let totalTokens: Int
    let costUSD: Double?
    let knownCostUSD: Double
    let providerCallCount: Int?
    let unpricedCalls: Int
    let usageUnknownCalls: Int
    let pricingKnown: Bool

    init(
        provider: String,
        modelID: String,
        usage: InlineCompletionUsage
    ) {
        self.provider = provider
        self.modelID = modelID
        self.inputTokens = usage.inputTokens
        self.outputTokens = usage.outputTokens
        self.cacheReadTokens = usage.cacheReadTokens
        self.cacheWriteTokens = usage.cacheWriteTokens
        self.totalTokens = usage.inputTokens + usage.outputTokens
        self.costUSD = usage.completeCostUSD
        self.knownCostUSD = usage.knownCostUSD
        self.providerCallCount = usage.providerCallCount
        self.unpricedCalls = usage.unpricedCalls
        self.usageUnknownCalls = usage.usageUnknownCalls
        self.pricingKnown = usage.completeCostUSD != nil
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schema, provider, modelID, inputTokens, outputTokens, cacheReadTokens, cacheWriteTokens,
            totalTokens, costUSD, pricingKnown, knownCostUSD, providerCallCount, unpricedCalls,
            usageUnknownCalls
    }
}

private struct CompletionGovernance: Encodable {
    let policySchema = InlineCompletionEventStore.policySchema
    let promptRecording: String

    init(replayMode: InlineCompletionReplayMode) {
        self.promptRecording = replayMode.harnPromptRecording
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case policySchema, promptRecording }
}

private struct UsageRecordLine: Encodable {
    let schemaVersion = 3
    let recordedAtMs: Int64
    let sessionID: String
    let provider: String
    let model: String
    let inputTokens: Int?
    let outputTokens: Int?
    let cacheReadTokens: Int?
    let cacheWriteTokens: Int?
    let costUSD: Double?
    let knownCostUSD: Double
    let providerCallCount: Int?
    let unpricedCalls: Int?
    let usageUnknownCalls: Int?
    let surface = "completion"
    let event: String
    let completionKind: HarnCompletionKind
    let recordID: String
    let contextHash: String

    init(provider: String, model: String, sessionID: String, contextHash: String, usage: InlineCompletionUsage?) {
        self.recordedAtMs = currentEpochMs()
        self.sessionID = sessionID
        self.provider = provider
        self.model = model
        self.inputTokens = usage?.inputTokens
        self.outputTokens = usage?.outputTokens
        self.cacheReadTokens = usage?.cacheReadTokens
        self.cacheWriteTokens = usage?.cacheWriteTokens
        self.costUSD = usage?.completeCostUSD
        self.knownCostUSD = usage?.knownCostUSD ?? 0
        self.providerCallCount = usage?.providerCallCount
        self.unpricedCalls = usage?.unpricedCalls
        self.usageUnknownCalls = usage?.usageUnknownCalls
        self.event = usage == nil ? "unreported" : "model_result"
        self.completionKind = .inlineInsert
        self.recordID = UUID().uuidString
        self.contextHash = prefixedContextHash(contextHash)
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schemaVersion, recordedAtMs, sessionID, provider, model, inputTokens, outputTokens,
            cacheReadTokens, cacheWriteTokens, costUSD, surface, event, completionKind, knownCostUSD,
            providerCallCount, unpricedCalls, usageUnknownCalls, recordID, contextHash
    }
}

private struct Metadata: Encodable {
    let language: String
    let chainID: String?
    let candidateIndex: Int?

    init(event: InlineCompletionReplayRecorder.ShownEvent) {
        self.language = event.language
        self.chainID = event.chainID
        self.candidateIndex = event.candidateIndex
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case language, chainID, candidateIndex }
}

private extension InlineCompletionReplayRecorder.Decision {
    var harnDecision: String {
        switch self {
        case .accepted:
            return "accepted"
        case .rejected:
            return "rejected"
        case .superseded:
            return "invalidated"
        case .timedOut:
            return "timed_out"
        case .dismissed:
            return "dismissed"
        }
    }
}

private extension InlineCompletionReplayMode {
    var harnPromptRecording: String {
        switch self {
        case .full:
            return "full"
        case .metadataOnly:
            return "metadata"
        case .off:
            return "off"
        }
    }
}

private func eventID(prefix: String, recordID: String, timestamp: String) -> String {
    "\(prefix)_\(shortSHA256("\(recordID):\(timestamp)"))"
}

private func hashPrompt(prefix: String, suffix: String) -> String {
    "sha256:\(shortSHA256("\(prefix)\u{0}\(suffix)", count: 64))"
}

private func prefixedContextHash(_ hash: String) -> String {
    hash.hasPrefix("sha256:") ? hash : "sha256:\(hash)"
}

private func shortSHA256(_ text: String, count: Int = 16) -> String {
    let digest = SHA256.hash(data: Data(text.utf8))
    return digest.hexEncodedString().prefix(count).description
}
private func currentEpochMs() -> Int64 {
    Int64(Date().timeIntervalSince1970 * 1_000)
}
