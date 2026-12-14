//
//  CostTracker.swift
//  burin
//
//  Tracks API usage costs settled by Harn.
//

import BurinCore
import Foundation
import SwiftUI

/// Per-model usage statistics
struct ModelUsageStats {
    var inputTokens: Int = 0
    var outputTokens: Int = 0
    /// nil means no producer reported the count; zero means it reported none.
    var cacheReadTokens: Int?
    var cacheWriteTokens: Int?
    var totalCostUSD: Double = 0.0
    var requestCount: Int = 0
}

@MainActor
class CostTracker: ObservableObject {
    static let shared = CostTracker()

    /// The UserDefaults instance used for persistence. Tests inject an
    /// isolated suite so parallel runs don't stomp on each other.
    private let defaults: UserDefaults

    /// Cumulative cost for this session in USD
    @Published private(set) var sessionCostUSD: Double = 0.0

    /// Per-model usage breakdown for the current session
    @Published private(set) var perModelUsage: [String: ModelUsageStats] = [:]

    /// Whether to show cost info in the chat panel footer
    @Published var showCostInChat: Bool {
        didSet { defaults.set(showCostInChat, forKey: "burin_showCostInChat") }
    }

    /// Whether the line under the composer adds token totals, model calls, and
    /// cost. Off by default: the composer then shows only context fullness,
    /// and only once a conversation is half full.
    @Published var showUsageInComposer: Bool {
        didSet { defaults.set(showUsageInComposer, forKey: Self.showUsageInComposerKey) }
    }
    static let showUsageInComposerKey = "burin_showUsageInComposer"

    /// Whether to show cost estimates before agent operations
    @Published var showCostEstimates: Bool {
        didSet { defaults.set(showCostEstimates, forKey: "burin_showCostEstimates") }
    }

    /// When true, display exact USD amounts; when false, show token counts
    @Published var showExactUSD: Bool {
        didSet { defaults.set(showExactUSD, forKey: "burin_showExactUSD") }
    }

    /// All-time cumulative cost in USD (persisted across sessions)
    @Published var allTimeCostUSD: Double {
        didSet { defaults.set(allTimeCostUSD, forKey: "burin_allTimeCostUSD") }
    }

    /// All-time total request count (persisted across sessions)
    @Published var allTimeRequestCount: Int {
        didSet { defaults.set(allTimeRequestCount, forKey: "burin_allTimeRequestCount") }
    }
    @Published private var allTimeHasReportedCost: Bool {
        didSet { defaults.set(allTimeHasReportedCost, forKey: "burin_allTimeHasReportedCost") }
    }
    @Published private var allTimeCostIsPartial: Bool {
        didSet { defaults.set(allTimeCostIsPartial, forKey: "burin_allTimeCostIsPartial") }
    }

    /// Cost accumulated in the current conversation (resets on clear)
    @Published private(set) var conversationCostUSD: Double = 0.0
    private var conversationHasReportedCost = false
    private var conversationCostIsPartial = false

    /// Token counts for the current conversation
    @Published private(set) var conversationInputTokens: Int = 0
    @Published private(set) var conversationOutputTokens: Int = 0

    /// Total session token counts
    var sessionInputTokens: Int {
        nativeRunUsage.values.reduce(0) { $0 + ($1.inputTokens ?? 0) }
    }
    var sessionOutputTokens: Int {
        nativeRunUsage.values.reduce(0) { $0 + ($1.outputTokens ?? 0) }
    }
    /// nil until some model reports the count, so the cards can say "not reported".
    var sessionCacheReadTokens: Int? {
        Self.sumReported(nativeRunUsage.values.map(\.cacheReadTokens))
    }
    var sessionCacheWriteTokens: Int? {
        Self.sumReported(nativeRunUsage.values.map(\.cacheWriteTokens))
    }

    private static func sumReported(_ counts: [Int?]) -> Int? {
        let reported = counts.compactMap { $0 }
        return reported.isEmpty ? nil : reported.reduce(0, +)
    }
    var sessionRequestCount: Int {
        nativeRunUsage.values.reduce(0) { $0 + ($1.callCount ?? 0) }
    }

    var formattedSessionInputTokens: String { formattedSessionTokens(\.inputTokens) }
    var formattedSessionOutputTokens: String { formattedSessionTokens(\.outputTokens) }
    var formattedSessionCacheReadTokens: String {
        formattedSessionTokens(\.cacheReadTokens, requiresEveryRunToReport: true)
    }
    var formattedSessionCacheWriteTokens: String {
        formattedSessionTokens(\.cacheWriteTokens, requiresEveryRunToReport: true)
    }
    var formattedSessionRequestCount: String {
        guard nativeRunUsage.values.contains(where: { ($0.callCount ?? 0) > 0 }) else {
            return SettingsL10n.Costs.notReported
        }
        return "\(sessionRequestCount)"
    }

    private func formattedSessionTokens(
        _ field: KeyPath<HarnSessionUsage, Int?>, requiresEveryRunToReport: Bool = false
    ) -> String {
        let runs = nativeRunUsage.values.filter { ($0.callCount ?? 0) > ($0.usageUnknownCalls ?? 0) }
        guard let total = Self.sumReported(runs.map { $0[keyPath: field] }) else {
            return SettingsL10n.Costs.notReported
        }
        let incomplete = nativeRunUsage.values.contains {
            ($0.usageUnknownCalls ?? 0) > 0
                || (requiresEveryRunToReport && ($0.callCount ?? 0) > 0 && $0[keyPath: field] == nil)
        }
        return (incomplete ? "at least " : "") + Self.formatTokenCount(total)
    }

    /// Steps in the current agent run (for cost summary message)
    private(set) var currentRunSteps: Int = 0
    private(set) var currentRunInputTokens: Int = 0
    private(set) var currentRunOutputTokens: Int = 0
    private(set) var currentRunCostUSD: Double = 0.0
    private var currentRunHasReportedCost = false
    private var currentRunCostIsPartial = false
    private struct ExternalRunUsage {
        var costUSD: Double
        var inputTokens: Int
        var outputTokens: Int
    }
    private var externalRunUsage: [String: ExternalRunUsage] = [:]
    private var sessionHasExternalCost = false
    /// The latest canonical snapshot for each native run. Repeated reads replace
    /// the same snapshot instead of counting its earlier totals again.
    @Published private var nativeRunUsage: [String: HarnSessionUsage] = [:]

    func recordNativeRunUsage(
        sourceID: String, usage: HarnSessionUsage,
        includeConversation: Bool = true, includeCurrentRun: Bool = true
    ) {
        let previous = nativeRunUsage[sourceID]
        nativeRunUsage[sourceID] = usage
        refreshPerModelUsage()
        let previousCost = previous?.reportedCost ?? 0
        let nextCost = usage.reportedCost ?? 0
        let costDelta = nextCost - previousCost
        let inputDelta = (usage.inputTokens ?? 0) - (previous?.inputTokens ?? 0)
        let outputDelta = (usage.outputTokens ?? 0) - (previous?.outputTokens ?? 0)
        let callDelta = (usage.callCount ?? 0) - (previous?.callCount ?? 0)

        let reported = usage.reportedCost != nil
        allTimeHasReportedCost = allTimeHasReportedCost || reported
        allTimeCostIsPartial = allTimeCostIsPartial || usage.isCostPartial

        sessionCostUSD += costDelta
        allTimeCostUSD += costDelta
        if includeConversation {
            conversationHasReportedCost = conversationHasReportedCost || reported
            conversationCostIsPartial = conversationCostIsPartial || usage.isCostPartial
            conversationCostUSD += costDelta
            conversationInputTokens += inputDelta
            conversationOutputTokens += outputDelta
        }
        if includeCurrentRun {
            currentRunHasReportedCost = currentRunHasReportedCost || reported
            currentRunCostIsPartial = currentRunCostIsPartial || usage.isCostPartial
            currentRunCostUSD += costDelta
            currentRunInputTokens += inputDelta
            currentRunOutputTokens += outputDelta
        }
        allTimeRequestCount += callDelta
    }

    func recordExternalCost(sourceID: String, totalCostUSD: Double, inputTokens: Int = 0, outputTokens: Int = 0) {
        let isFirstSnapshot = externalRunUsage[sourceID] == nil
        let previous = externalRunUsage[sourceID] ?? ExternalRunUsage(
            costUSD: 0,
            inputTokens: 0,
            outputTokens: 0
        )
        let next = ExternalRunUsage(
            costUSD: max(previous.costUSD, totalCostUSD),
            inputTokens: max(previous.inputTokens, inputTokens),
            outputTokens: max(previous.outputTokens, outputTokens)
        )
        let costDelta = max(0, next.costUSD - previous.costUSD)
        let inputDelta = max(0, next.inputTokens - previous.inputTokens)
        let outputDelta = max(0, next.outputTokens - previous.outputTokens)
        externalRunUsage[sourceID] = next
        guard isFirstSnapshot || costDelta > 0 || inputDelta > 0 || outputDelta > 0 else { return }
        sessionHasExternalCost = true
        conversationHasReportedCost = true
        currentRunHasReportedCost = true
        allTimeHasReportedCost = true
        sessionCostUSD += costDelta
        allTimeCostUSD += costDelta
        conversationCostUSD += costDelta
        currentRunCostUSD += costDelta
        conversationInputTokens += inputDelta
        conversationOutputTokens += outputDelta
        currentRunInputTokens += inputDelta
        currentRunOutputTokens += outputDelta
    }

    /// Call at the start of each agent run to reset per-run counters
    func beginAgentRun() {
        currentRunSteps = 0
        currentRunInputTokens = 0
        currentRunOutputTokens = 0
        currentRunCostUSD = 0.0
        currentRunHasReportedCost = false
        currentRunCostIsPartial = false
    }

    /// Increment agent run step count (called per iteration of the agent loop)
    func incrementRunStep() {
        currentRunSteps += 1
    }

    /// Format the session cost for display
    var formattedCost: String {
        let reported = sessionHasExternalCost
            || nativeRunUsage.values.contains { $0.reportedCost != nil }
        return formattedReportedCost(
            sessionCostUSD, reported: reported, partial: nativeRunUsage.values.contains(where: \.isCostPartial)
        )
    }

    /// Format the conversation cost for display
    var formattedConversationCost: String {
        formattedReportedCost(conversationCostUSD, reported: conversationHasReportedCost, partial: conversationCostIsPartial)
    }

    /// Format the all-time cost for display
    var formattedAllTimeCost: String {
        formattedReportedCost(allTimeCostUSD, reported: allTimeHasReportedCost, partial: allTimeCostIsPartial)
    }

    /// Tokens and cost of the just-completed agent run, e.g. "123.6K tokens, $0.0051".
    var agentRunUsage: String? {
        guard currentRunCostUSD > 0 || (currentRunInputTokens + currentRunOutputTokens) > 0 else { return nil }
        let totalTokens = currentRunInputTokens + currentRunOutputTokens
        let tokenStr = formatTokenCountStatic(totalTokens)
        let costStr = formattedReportedCost(currentRunCostUSD, reported: currentRunHasReportedCost, partial: currentRunCostIsPartial)
        return "\(tokenStr) tokens, \(costStr)"
    }

    /// Reset per-conversation cost (call when conversation is cleared)
    func resetConversation() {
        conversationCostUSD = 0.0
        conversationHasReportedCost = false
        conversationCostIsPartial = false
        conversationInputTokens = 0
        conversationOutputTokens = 0
    }

    /// Reset session stats but preserve all-time totals
    func resetSession() {
        sessionCostUSD = 0.0
        sessionHasExternalCost = false
        perModelUsage.removeAll()
        nativeRunUsage.removeAll()
        conversationCostUSD = 0.0
        conversationHasReportedCost = false
        conversationCostIsPartial = false
        conversationInputTokens = 0
        conversationOutputTokens = 0
    }

    /// Reset everything including all-time totals
    func resetAllTime() {
        resetSession()
        allTimeCostUSD = 0.0
        allTimeRequestCount = 0
        allTimeHasReportedCost = false
        allTimeCostIsPartial = false
    }

    /// Legacy reset (same as resetSession)
    func reset() {
        resetSession()
    }

    // MARK: - Formatting Helpers

    private func refreshPerModelUsage() {
        var result: [String: ModelUsageStats] = [:]
        let runs = nativeRunUsage.values.filter { ($0.callCount ?? 0) > 0 }
        guard runs.allSatisfy({ $0.models?.count == 1 && $0.costUSD != nil && !$0.isCostPartial }) else {
            perModelUsage = result
            return
        }
        for usage in runs {
            guard let model = usage.models?.first, !model.isEmpty, let cost = usage.reportedCost else { continue }
            var stats = result[model] ?? ModelUsageStats()
            stats.inputTokens += usage.inputTokens ?? 0
            stats.outputTokens += usage.outputTokens ?? 0
            stats.requestCount += usage.callCount ?? 0
            stats.totalCostUSD += cost
            if let read = usage.cacheReadTokens { stats.cacheReadTokens = (stats.cacheReadTokens ?? 0) + read }
            if let write = usage.cacheWriteTokens { stats.cacheWriteTokens = (stats.cacheWriteTokens ?? 0) + write }
            result[model] = stats
        }
        perModelUsage = result
    }

    private func formattedReportedCost(_ cost: Double, reported: Bool, partial: Bool) -> String {
        guard reported else { return SettingsL10n.Costs.notReported }
        return (partial ? "at least " : "") + formatCost(cost)
    }

    private func formatCost(_ cost: Double) -> String {
        if cost == 0 {
            return "$0.00"
        } else if cost < 0.01 {
            return String(format: "$%.4f", cost)
        } else {
            return String(format: "$%.2f", cost)
        }
    }

    /// Format token count for display (e.g., "12.5K tokens")
    static func formatTokenCount(_ count: Int) -> String {
        CostCalculator.formatTokenCount(count)
    }

    private func formatTokenCountStatic(_ count: Int) -> String {
        CostTracker.formatTokenCount(count)
    }

    /// Format cost or token count based on user preference
    func formatCostOrTokens(cost: Double, tokens: Int) -> String {
        if showExactUSD {
            return String(format: "$%.4f", cost)
        } else {
            if tokens >= 1000 {
                return String(format: "%.1fK tokens", Double(tokens) / 1000.0)
            }
            return "\(tokens) tokens"
        }
    }

    private convenience init() {
        self.init(defaults: .standard)
    }

    /// Initializer for testing with a custom UserDefaults suite.
    /// Each test should create its own suite so parallel runs are isolated.
    init(defaults: UserDefaults) {
        let priorCost = defaults.double(forKey: "burin_allTimeCostUSD")
        let priorRequests = defaults.integer(forKey: "burin_allTimeRequestCount")
        let reported = defaults.object(forKey: "burin_allTimeHasReportedCost") as? Bool
            ?? (priorRequests > 0 || priorCost > 0)
        self.defaults = defaults
        self.showCostInChat = defaults.object(forKey: "burin_showCostInChat") as? Bool ?? true
        self.showCostEstimates = defaults.object(forKey: "burin_showCostEstimates") as? Bool ?? true
        self.showUsageInComposer = defaults.bool(forKey: Self.showUsageInComposerKey)
        self.showExactUSD = defaults.object(forKey: "burin_showExactUSD") as? Bool ?? false
        self.allTimeCostUSD = priorCost
        self.allTimeRequestCount = priorRequests
        self.allTimeHasReportedCost = reported
        self.allTimeCostIsPartial = defaults.object(forKey: "burin_allTimeCostIsPartial") as? Bool
            ?? reported
    }
}
