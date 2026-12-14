//
//  PerformanceMonitorService.swift
//  burin
//
//  Aggregates RAM/CPU, LSP server status, tree-sitter parse times,
//  widget runtime state, canvas frame pacing, and agent token consumption
//  into a single observable snapshot for the developer performance overlay.
//
//  Sampling is gated on `isActive` — when the overlay isn't visible the
//  service is paused and `ParseTimeRecorder` is disabled, so the IDE pays
//  no measurement overhead in normal use.
//

import Foundation
import SwiftUI
import BurinCore

@MainActor
final class PerformanceMonitorService: ObservableObject {
    static let shared = PerformanceMonitorService()

    /// How often to refresh the snapshot (~ 1.5 Hz keeps the HUD legible
    /// without burning the laptop battery).
    private static let pollInterval: TimeInterval = 0.7

    @Published private(set) var snapshot: PerformanceSnapshot = .empty
    @Published private(set) var isActive: Bool = false

    private let sampler = ProcessResourceSampler()
    private var pollTask: Task<Void, Never>?

    private init() {}

    func start() {
        guard !isActive else { return }
        isActive = true
        ParseTimeRecorder.shared.setEnabled(true)
        CanvasFramePacingRecorder.shared.setEnabled(true)
        snapshot = collectSnapshot()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.pollInterval * 1_000_000_000))
                await MainActor.run {
                    guard let self else { return }
                    self.snapshot = self.collectSnapshot()
                }
            }
        }
    }

    func stop() {
        guard isActive else { return }
        isActive = false
        pollTask?.cancel()
        pollTask = nil
        ParseTimeRecorder.shared.setEnabled(false)
        ParseTimeRecorder.shared.reset()
        CanvasFramePacingRecorder.shared.setEnabled(false)
        CanvasFramePacingRecorder.shared.reset()
        snapshot = .empty
    }

    func resetParseStats() {
        ParseTimeRecorder.shared.reset()
        CanvasFramePacingRecorder.shared.reset()
        snapshot = collectSnapshot()
    }

    // MARK: - Sampling

    func collectSnapshot() -> PerformanceSnapshot {
        let resource = sampler.sample()
        let parseStats = ParseTimeRecorder.shared.aggregate()
        let canvasFrames = CanvasFramePacingRecorder.shared.aggregate()
        let widgetRuntime = DashboardWidgetRuntime.shared.diagnostics
        let lspStatuses = LSPManager.shared.activeServers
            .map { LSPStatus(language: $0.key, isRunning: $0.value) }
            .sorted { $0.language < $1.language }

        let tracker = CostTracker.shared
        let topModels = tracker.perModelUsage
            .map { (modelId: $0.key, stats: $0.value) }
            .sorted { ($0.stats.inputTokens + $0.stats.outputTokens) > ($1.stats.inputTokens + $1.stats.outputTokens) }
            .prefix(3)
            .map { ModelUsageRow(
                modelId: $0.modelId,
                inputTokens: $0.stats.inputTokens,
                outputTokens: $0.stats.outputTokens,
                requestCount: $0.stats.requestCount
            ) }

        let tokens = TokenSnapshot(
            sessionInputTokens: tracker.sessionInputTokens,
            sessionOutputTokens: tracker.sessionOutputTokens,
            sessionCacheReadTokens: tracker.sessionCacheReadTokens,
            sessionCacheWriteTokens: tracker.sessionCacheWriteTokens,
            sessionRequestCount: tracker.sessionRequestCount,
            sessionCostUSD: tracker.sessionCostUSD,
            conversationInputTokens: tracker.conversationInputTokens,
            conversationOutputTokens: tracker.conversationOutputTokens,
            perModelTopUsage: topModels
        )

        let registry = HarnSessionRegistry.shared
        let sessions = HarnSessionSnapshot(
            liveCount: registry.liveCount,
            totalCount: registry.entries.count
        )

        return PerformanceSnapshot(
            resource: resource,
            parseStats: parseStats,
            canvasFrames: canvasFrames,
            widgetRuntime: widgetRuntime,
            lspStatuses: lspStatuses,
            tokens: tokens,
            harnSessions: sessions
        )
    }
}

// MARK: - Snapshot value types

struct PerformanceSnapshot: Equatable {
    let resource: ProcessResourceSnapshot
    let parseStats: [ParseLanguageStats]
    let canvasFrames: CanvasFramePacingStats
    let widgetRuntime: DashboardWidgetRuntimeDiagnostics
    let lspStatuses: [LSPStatus]
    let tokens: TokenSnapshot
    let harnSessions: HarnSessionSnapshot

    static let empty = PerformanceSnapshot(
        resource: ProcessResourceSnapshot(residentBytes: 0, cpuPercent: 0),
        parseStats: [],
        canvasFrames: .empty,
        widgetRuntime: .empty(),
        lspStatuses: [],
        tokens: .empty,
        harnSessions: HarnSessionSnapshot(liveCount: 0, totalCount: 0)
    )

    static func == (lhs: PerformanceSnapshot, rhs: PerformanceSnapshot) -> Bool {
        lhs.resource == rhs.resource
            && lhs.parseStats == rhs.parseStats
            && lhs.canvasFrames == rhs.canvasFrames
            && lhs.widgetRuntime == rhs.widgetRuntime
            && lhs.lspStatuses == rhs.lspStatuses
            && lhs.tokens == rhs.tokens
            && lhs.harnSessions == rhs.harnSessions
    }
}

struct LSPStatus: Equatable, Identifiable {
    let language: String
    let isRunning: Bool
    var id: String { language }
}

struct TokenSnapshot: Equatable {
    let sessionInputTokens: Int
    let sessionOutputTokens: Int
    let sessionCacheReadTokens: Int?
    let sessionCacheWriteTokens: Int?
    let sessionRequestCount: Int
    let sessionCostUSD: Double
    let conversationInputTokens: Int
    let conversationOutputTokens: Int
    let perModelTopUsage: [ModelUsageRow]

    var sessionTotalTokens: Int { sessionInputTokens + sessionOutputTokens }

    static let empty = TokenSnapshot(
        sessionInputTokens: 0,
        sessionOutputTokens: 0,
        sessionCacheReadTokens: nil,
        sessionCacheWriteTokens: nil,
        sessionRequestCount: 0,
        sessionCostUSD: 0,
        conversationInputTokens: 0,
        conversationOutputTokens: 0,
        perModelTopUsage: []
    )
}

struct ModelUsageRow: Equatable, Identifiable {
    let modelId: String
    let inputTokens: Int
    let outputTokens: Int
    let requestCount: Int
    var id: String { modelId }
}

struct HarnSessionSnapshot: Equatable {
    let liveCount: Int
    let totalCount: Int
}
