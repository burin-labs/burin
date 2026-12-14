//
//  LLMCallMetadata.swift
//  BurinCore
//
//  Per-LLM-call telemetry surfaced to the IDE's Metadata pane. Sourced
//  from PipelineTrace spans (agent-loop / notebook sessions) and from
//  harn-dap DAP `output` events of category `telemetry` (debug launches).
//
//  Cross-platform: no Apple-only imports.
//

import Foundation

public struct LLMCallMetadata: Identifiable, Sendable {
    public let id: UUID
    public let sessionId: UUID
    public let timestamp: Date
    public let model: String
    public let provider: String
    public let phase: String?
    public let promptTokens: Int?
    public let completionTokens: Int?
    public let costUSD: Double?
    public let firstTokenLatencyMs: Int?
    public let totalLatencyMs: Int?
    public let toolCallCount: Int
    public let toolCallMs: Int?

    public init(
        id: UUID = UUID(),
        sessionId: UUID,
        timestamp: Date = Date(),
        model: String,
        provider: String,
        phase: String? = nil,
        promptTokens: Int? = nil,
        completionTokens: Int? = nil,
        costUSD: Double? = nil,
        firstTokenLatencyMs: Int? = nil,
        totalLatencyMs: Int? = nil,
        toolCallCount: Int = 0,
        toolCallMs: Int? = nil
    ) {
        self.id = id
        self.sessionId = sessionId
        self.timestamp = timestamp
        self.model = model
        self.provider = provider
        self.phase = phase
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.costUSD = costUSD
        self.firstTokenLatencyMs = firstTokenLatencyMs
        self.totalLatencyMs = totalLatencyMs
        self.toolCallCount = toolCallCount
        self.toolCallMs = toolCallMs
    }

    /// Parse a `telemetry` DAP output body into an `LLMCallMetadata` entry.
    /// Accepts payloads without an explicit `provider` — harn-dap trace
    /// events only carry `model`, and requiring provider used to drop
    /// every incoming event and leave the pane stuck on "No LLM calls
    /// yet" despite an actively chattering agent. When provider is
    /// absent, fall back to a heuristic on the model ID (e.g. "qwen3.5…"
    /// → "ollama"/"openrouter"/"—") or finally to a placeholder so the
    /// row at least records the model + usage numbers.
    public static func parse(
        dapTelemetry body: [String: Any],
        sessionId: UUID
    ) -> LLMCallMetadata? {
        guard let model = body["model"] as? String else { return nil }
        let provider = (body["provider"] as? String)
            ?? ProviderRegistry.inferProviderFromModelID(model)
            ?? "—"
        let toolCalls = body["tool_calls"] as? [[String: Any]] ?? []
        let toolTotal = toolCalls.compactMap { $0["ms"] as? Int }.reduce(0, +)
        return LLMCallMetadata(
            sessionId: sessionId,
            model: model,
            provider: provider,
            phase: body["phase"] as? String,
            promptTokens: body["prompt_tokens"] as? Int,
            completionTokens: body["completion_tokens"] as? Int,
            costUSD: body["cost_usd"] as? Double,
            firstTokenLatencyMs: body["first_token_ms"] as? Int,
            totalLatencyMs: body["total_ms"] as? Int,
            toolCallCount: toolCalls.count,
            toolCallMs: toolCalls.isEmpty ? nil : toolTotal
        )
    }
}
