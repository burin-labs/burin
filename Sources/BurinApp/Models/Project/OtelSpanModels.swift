//
//  OtelSpanModels.swift
//  burin
//
//  Shared span decoding, tree flattening, and layout math for the runs sidebar
//  waterfall viewer.
//

import BurinCore
import Foundation
import SwiftUI

struct SpanEventSummary: Equatable, Codable {
    let name: String
    let offsetMs: Int64
    let attributes: [String: JSONValue]

    enum CodingKeys: String, SnakeCaseCodingKey { case name, offsetMs, attributes }
}

struct SpanSummary: Identifiable, Equatable, Codable {
    let spanID: String
    let parentSpanID: String?
    let name: String
    let startMs: Int64
    let endMs: Int64
    let status: String
    let attributes: [String: JSONValue]
    let events: [SpanEventSummary]

    enum CodingKeys: String, SnakeCaseCodingKey {
        case spanID, parentSpanID, name, startMs, endMs, status, attributes, events
    }

    init(
        spanID: String,
        parentSpanID: String?,
        name: String,
        startMs: Int64,
        endMs: Int64,
        status: String,
        attributes: [String: JSONValue],
        events: [SpanEventSummary] = []
    ) {
        self.spanID = spanID
        self.parentSpanID = parentSpanID
        self.name = name
        self.startMs = startMs
        self.endMs = endMs
        self.status = status
        self.attributes = attributes
        self.events = events
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        spanID = try container.decode(String.self, forKey: .spanID)
        parentSpanID = try container.decodeIfPresent(String.self, forKey: .parentSpanID)
        name = try container.decode(String.self, forKey: .name)
        startMs = try container.decode(Int64.self, forKey: .startMs)
        endMs = try container.decode(Int64.self, forKey: .endMs)
        status = try container.decode(String.self, forKey: .status)
        attributes = try container.decode([String: JSONValue].self, forKey: .attributes)
        events = try container.decodeIfPresent([SpanEventSummary].self, forKey: .events) ?? []
    }

    init(_ span: HarnRunTraceSpanRecord) {
        let start = Int64(clamping: span.startMs)
        let duration = Int64(clamping: span.durationMs)
        let end = start.addingReportingOverflow(duration)
        var attributes = span.metadata.mapValues(JSONValue.init)
        let status = attributes["result.status"]?.stringValue ?? "unset"
        attributes["result.status"] = attributes["result.status"] ?? .string(status)
        attributes["result.duration_ms"] = .number(Double(duration))
        attributes["harn.kind"] = .string(span.kind)
        attributes["harn.span_id"] = .string(String(span.spanId))
        if let costUSD = span.costUsd {
            attributes["cost_usd"] = .number(costUSD)
        }
        if let parentSpanID = span.parentSpanId {
            attributes["harn.parent_span_id"] = .string(String(parentSpanID))
        }

        self.init(
            spanID: String(span.spanId),
            parentSpanID: span.parentSpanId.map(String.init),
            name: span.name.isEmpty ? "span" : span.name,
            startMs: start,
            endMs: end.overflow ? Int64.max : end.partialValue,
            status: status,
            attributes: attributes,
            events: span.events.map {
                SpanEventSummary(
                    name: $0.name.isEmpty ? "event" : $0.name,
                    offsetMs: Int64(clamping: $0.offsetMs),
                    attributes: $0.attributes.mapValues(JSONValue.init)
                )
            }
        )
    }

    var id: String { spanID }

    var durationMs: Int64 {
        max(endMs - startMs, 0)
    }

    var prominentStatus: String {
        attributes["result.status"]?.stringValue ?? status
    }

    var prominentDurationMs: Int64 {
        attributes["result.duration_ms"]?.int64Value ?? durationMs
    }

    /// Lower-cased `harn.kind` if present — `pipeline`, `tool_call`,
    /// `llm_call`, `user_timing`, etc. Falls back to an empty string so
    /// view code can switch on it without unwrapping.
    var harnKind: String {
        (attributes["harn.kind"]?.stringValue ?? "").lowercased()
    }

    /// True when the span was emitted by `std/timing` (Burin pipeline
    /// authors' scoped duration spans), so the waterfall can mark them
    /// distinctly from runtime LLM/tool spans.
    var isUserTiming: Bool {
        harnKind == "user_timing"
    }

    var harnAttributes: [String: JSONValue] {
        groupedAttributes(matching: "harn.")
    }

    var llmAttributes: [String: JSONValue] {
        groupedAttributes(matching: "llm.")
    }

    var remainingAttributes: [String: JSONValue] {
        attributes
            .filter { key, _ in
                !key.hasPrefix("harn.") && !key.hasPrefix("llm.")
            }
    }

    private func groupedAttributes(matching prefix: String) -> [String: JSONValue] {
        attributes.filter { key, _ in key.hasPrefix(prefix) }
    }
}

struct SpanWaterfallRow: Identifiable, Equatable {
    let span: SpanSummary
    let depth: Int

    var id: String { span.id }

    static func rows(from spans: [SpanSummary]) -> [SpanWaterfallRow] {
        let sortedSpans = spans.sorted(by: spanSort)
        let groupedByParent = Dictionary(grouping: sortedSpans, by: \.parentSpanID)
        let knownSpanIDs = Set(sortedSpans.map(\.spanID))

        let rootSpans = sortedSpans.filter { span in
            guard let parentSpanID = span.parentSpanID else { return true }
            return !knownSpanIDs.contains(parentSpanID)
        }

        var rows: [SpanWaterfallRow] = []
        var visited: Set<String> = []
        for rootSpan in rootSpans.sorted(by: spanSort) {
            appendRows(
                span: rootSpan,
                depth: 0,
                groupedByParent: groupedByParent,
                visited: &visited,
                rows: &rows
            )
        }
        return rows
    }

    private static func appendRows(
        span: SpanSummary,
        depth: Int,
        groupedByParent: [String?: [SpanSummary]],
        visited: inout Set<String>,
        rows: inout [SpanWaterfallRow]
    ) {
        // Guard against cycles (back-edges in parent_span_id) and a span
        // reachable via two parents: expand each span at most once.
        guard visited.insert(span.spanID).inserted else { return }
        rows.append(SpanWaterfallRow(span: span, depth: depth))
        let children = (groupedByParent[span.spanID] ?? []).sorted(by: spanSort)
        for child in children {
            appendRows(
                span: child,
                depth: depth + 1,
                groupedByParent: groupedByParent,
                visited: &visited,
                rows: &rows
            )
        }
    }

    private static func spanSort(_ lhs: SpanSummary, _ rhs: SpanSummary) -> Bool {
        if lhs.startMs != rhs.startMs {
            return lhs.startMs < rhs.startMs
        }
        if lhs.durationMs != rhs.durationMs {
            return lhs.durationMs > rhs.durationMs
        }
        return lhs.name < rhs.name
    }
}

enum SpanWaterfallMath {
    static func runStartMs(for spans: [SpanSummary]) -> Int64 {
        spans.map(\.startMs).min() ?? 0
    }

    static func runEndMs(for spans: [SpanSummary]) -> Int64 {
        spans.map(\.endMs).max() ?? 0
    }

    static func totalDurationMs(for spans: [SpanSummary]) -> Int64 {
        max(runEndMs(for: spans) - runStartMs(for: spans), 1)
    }

    static func barWidth(
        for span: SpanSummary,
        runStartMs: Int64,
        totalDurationMs: Int64,
        availableWidth: CGFloat
    ) -> CGFloat {
        guard availableWidth > 0 else { return 0 }
        let normalizedDuration = CGFloat(max(span.endMs - span.startMs, 0))
        let width = normalizedDuration / CGFloat(max(totalDurationMs, 1)) * availableWidth
        return max(width.rounded(), span.durationMs > 0 ? CGFloat(1) : CGFloat(0))
    }

    static func barOffset(
        for span: SpanSummary,
        runStartMs: Int64,
        totalDurationMs: Int64,
        availableWidth: CGFloat
    ) -> CGFloat {
        guard availableWidth > 0 else { return 0 }
        let normalizedOffset = CGFloat(max(span.startMs - runStartMs, 0))
        let offset = normalizedOffset / CGFloat(max(totalDurationMs, 1)) * availableWidth
        return offset.rounded()
    }

    static func formattedDuration(_ durationMs: Int64) -> String {
        if durationMs >= 1_000 {
            return String(format: "%.1fs", Double(durationMs) / 1_000)
        }
        return "\(durationMs) ms"
    }
}

enum RunSpanLoadState: Equatable {
    case idle
    case loadingSpans(traceID: String)
    case loaded(traceID: String)
    case empty(message: String)
    case failed(message: String)
}
