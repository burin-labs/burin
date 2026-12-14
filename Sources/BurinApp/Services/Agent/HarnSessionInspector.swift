//
//  HarnSessionInspector.swift
//  burin
//
//  Queries Harn for public session projections so the UI can reflect
//  persisted run state without parsing private run records directly.
//

import Foundation
import BurinCore

struct HarnSessionUsage: Decodable {
    var inputTokens: Int?
    var outputTokens: Int?
    var totalDurationMs: Int?
    var callCount: Int?
    var totalCost: Double?
    var costUSD: Double?
    var knownCostUSD: Double?
    var usageUnknownCalls: Int?
    var cacheReadTokens: Int?
    var cacheWriteTokens: Int?
    /// The priced portion in `totalCost` is all Harn could price, not the whole spend.
    var isCostPartial: Bool = false
    var models: [String]?

    enum CodingKeys: String, SnakeCaseCodingKey {
        case inputTokens, outputTokens, totalDurationMs, callCount, totalCost, costUSD, knownCostUSD,
            usageUnknownCalls, cacheReadTokens, cacheWriteTokens, models
    }

    init(_ usage: HarnRunViewUsage) {
        inputTokens = usage.inputTokens
        outputTokens = usage.outputTokens
        totalDurationMs = usage.totalDurationMs
        callCount = usage.callCount
        totalCost = usage.totalCost
        costUSD = usage.costUsd
        knownCostUSD = usage.knownCostUsd
        usageUnknownCalls = usage.usageUnknownCalls
        cacheReadTokens = usage.cacheReadTokens
        cacheWriteTokens = usage.cacheWriteTokens
        isCostPartial = usage.isCostPartial || (usage.callCount > 0 && usage.costUsd == nil)
        models = usage.models
    }

    var totalTokens: Int {
        (inputTokens ?? 0) + (outputTokens ?? 0)
    }

    var reportedCost: Double? {
        guard costUSD != nil || (callCount ?? 0) > 0 else { return nil }
        return knownCostUSD ?? totalCost ?? costUSD
    }
}

struct HarnSessionMetadata: Decodable {
    var persistedPath: String?
    var status: String?
    var workflow: String?
    var recipeName: String?
    var recipeSummary: String?
    var task: String?
    var summary: String?
    var visibleText: String?
    var transcriptState: String?
    var messageCount: Int?
    var eventCount: Int?
    var assetCount: Int?
    var delegatedTaskCount: Int?
    var usage: HarnSessionUsage?

    enum CodingKeys: String, SnakeCaseCodingKey {
        case persistedPath, status, workflow, recipeName, recipeSummary, task, summary, visibleText,
            transcriptState, messageCount, eventCount, assetCount, delegatedTaskCount, usage
    }

    var statusIcon: String {
        switch transcriptState ?? status ?? "active" {
        case "archived":
            return "archivebox"
        case "forked":
            return "arrow.triangle.branch"
        case "abandoned":
            return "xmark.circle"
        default:
            return "clock.arrow.circlepath"
        }
    }

    var badgeText: String {
        let messages = messageCount ?? 0
        return "\(messages) \(messages == 1 ? "message" : "messages")"
    }

    var detailText: String {
        let state = transcriptState ?? status ?? "active"
        let messages = messageCount ?? 0
        let assets = assetCount ?? 0
        let prefix = recipeName?.isEmpty == false ? "\(recipeName!.capitalized), " : ""
        if assets > 0 {
            return "\(prefix)\(state.capitalized) session, \(messages) messages, \(assets) assets"
        }
        return "\(prefix)\(state.capitalized) session, \(messages) messages"
    }

    var usageDetailText: String? {
        guard let usage else { return nil }
        var parts: [String] = []
        if let reportedCost = usage.reportedCost {
            parts.append(Self.formatCost(reportedCost, partial: usage.isCostPartial))
        }
        if let callCount = usage.callCount, callCount > 0 {
            parts.append("\(callCount) call\(callCount == 1 ? "" : "s")")
        }
        return parts.isEmpty ? nil : parts.metadataJoined()
    }

    static func formatCost(_ cost: Double, partial: Bool = false) -> String {
        let text = cost < 0.01 ? String(format: "$%.4f", cost) : String(format: "$%.2f", cost)
        return partial ? "at least \(text)" : text
    }
}

@MainActor
final class HarnSessionInspector: ObservableObject {
    static let shared = HarnSessionInspector()

    @Published private(set) var metadataByPath: [String: HarnSessionMetadata] = [:]

    private var inflightPaths: Set<String> = []
    private var runViewByPath: [String: HarnRunView] = [:]
    private var restoredHistoryByPath: [String: [[String: Any]]] = [:]
    private var restoredEntriesByPath: [String: [ChatEntry]] = [:]

    func metadata(for conversation: SavedConversation) -> HarnSessionMetadata? {
        guard let path = conversation.lastRunRecordPath else { return nil }
        return metadataByPath[path]
    }

    func prefetch(conversations: [SavedConversation], projectRoot: String) {
        guard !projectRoot.isEmpty else { return }
        for conversation in conversations {
            guard let path = conversation.lastRunRecordPath, !path.isEmpty else { continue }
            inspect(path: path, projectRoot: projectRoot)
        }
    }

    func inspect(path: String, projectRoot: String) {
        guard !path.isEmpty, !projectRoot.isEmpty else { return }
        guard metadataByPath[path] == nil, !inflightPaths.contains(path) else { return }
        inflightPaths.insert(path)

        Task {
            _ = await self.inspectMetadata(path: path, projectRoot: projectRoot)
        }
    }

    func inspectMetadata(path: String, projectRoot: String) async -> HarnSessionMetadata? {
        guard !path.isEmpty, !projectRoot.isEmpty else { return nil }
        if let cached = metadataByPath[path] {
            return cached
        }
        let metadata: HarnSessionMetadata?
        if let view = await projectedRunView(path: path, projectRoot: projectRoot) {
            metadata = Self.metadata(from: view, persistedPath: path)
        } else {
            metadata = nil
        }

        inflightPaths.remove(path)
        if let metadata {
            metadataByPath[path] = metadata
        }
        return metadata
    }

    func restoreMessageHistory(path: String, projectRoot: String) async -> [[String: Any]]? {
        guard !path.isEmpty, !projectRoot.isEmpty else { return nil }
        if let cached = restoredHistoryByPath[path] {
            return cached
        }

        guard let view = await projectedRunView(path: path, projectRoot: projectRoot) else {
            return nil
        }

        let restored = Self.runtimeMessages(from: view)
        await MainActor.run {
            self.restoredHistoryByPath[path] = restored
        }
        return restored
    }

    func restoreEntries(path: String, projectRoot: String) async -> [ChatEntry]? {
        guard !path.isEmpty, !projectRoot.isEmpty else { return nil }
        if let cached = restoredEntriesByPath[path] {
            return cached
        }
        guard let view = await projectedRunView(path: path, projectRoot: projectRoot) else {
            return nil
        }

        let restored = Self.chatEntries(from: view)
        await MainActor.run {
            self.restoredEntriesByPath[path] = restored
        }
        return restored
    }

    private func projectedRunView(path: String, projectRoot: String) async -> HarnRunView? {
        if let cached = runViewByPath[path] {
            return cached
        }
        guard !path.isEmpty, !projectRoot.isEmpty else {
            return nil
        }
        let loader = HarnRunSessionViewLoader()
        guard let view = try? await loader.runViewAsync(path: path, projectRoot: projectRoot) else {
            return nil
        }
        await MainActor.run {
            self.runViewByPath[path] = view
        }
        return view
    }

    private static func sanitizedVisibleFragment(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        // Strip any fenced code block (the model may display code alongside
        // narration with a variety of info strings) and any tool-result
        // envelope. Both are internal channels, not user-facing prose.
        var sanitized = text.replacingOccurrences(
            of: #"(?s)```[^\n]*\n.*?```"#,
            with: "",
            options: .regularExpression
        )
        sanitized = sanitized.replacingOccurrences(
            of: #"(?s)<tool_result[^>]*>.*?</tool_result>"#,
            with: "",
            options: .regularExpression
        )
        return sanitized
    }

    static func sanitizedVisibleText(_ text: String) -> String {
        let trimmed = sanitizedVisibleFragment(text).trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return ""
        }
        return trimmed
    }
}
