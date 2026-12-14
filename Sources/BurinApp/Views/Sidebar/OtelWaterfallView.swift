//
//  OtelWaterfallView.swift
//  burin
//
//  Inline waterfall viewer for selected orchestrator runs.
//

import BurinCore
import SwiftUI

struct OtelWaterfallView: View {
    let spans: [SpanSummary]

    @State private var selectedSpan: SpanSummary?

    private var rows: [SpanWaterfallRow] {
        SpanWaterfallRow.rows(from: spans)
    }

    private var runStartMs: Int64 {
        SpanWaterfallMath.runStartMs(for: spans)
    }

    private var totalDurationMs: Int64 {
        SpanWaterfallMath.totalDurationMs(for: spans)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            HStack(alignment: .firstTextBaseline) {
                Text("OpenTelemetry Waterfall")
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                Spacer()
                Text(SpanWaterfallMath.formattedDuration(totalDurationMs))
                    .font(.burin(BurinFontSize.micro, design: .monospaced))
                    .foregroundColor(.secondary)
            }

            GeometryReader { proxy in
                let chartWidth = chartColumnWidth(for: proxy.size.width)

                VStack(alignment: .leading, spacing: BurinSpacing.xs) {
                    axisRow(chartWidth: chartWidth)

                    ForEach(rows) { row in
                        spanRow(row: row, chartWidth: chartWidth)
                    }
                }
            }
            .frame(minHeight: CGFloat(max(rows.count, 1)) * 24 + 26)
        }
        .padding(BurinSpacing.sm)
        .background(BurinColors.surfaceSubtle)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .sheet(item: $selectedSpan) { span in
            SpanAttributeSheet(span: span)
        }
    }

    private func chartColumnWidth(for availableWidth: CGFloat) -> CGFloat {
        max(min(availableWidth * 0.42, 280), 160)
    }

    private func axisRow(chartWidth: CGFloat) -> some View {
        HStack(spacing: BurinSpacing.sm) {
            VStack(alignment: .leading, spacing: BurinSpacing.xxs) {
                HStack {
                    Text("0 ms")
                    Spacer()
                    Text(SpanWaterfallMath.formattedDuration(totalDurationMs))
                }
                .font(.burin(BurinFontSize.micro, design: .monospaced))
                .foregroundColor(.secondary)

                Rectangle()
                    .fill(BurinColors.borderSubtle)
                    .frame(width: chartWidth, height: 1)
            }
            Spacer()
        }
    }

    private func spanRow(row: SpanWaterfallRow, chartWidth: CGFloat) -> some View {
        let width = SpanWaterfallMath.barWidth(
            for: row.span,
            runStartMs: runStartMs,
            totalDurationMs: totalDurationMs,
            availableWidth: chartWidth
        )
        let offset = SpanWaterfallMath.barOffset(
            for: row.span,
            runStartMs: runStartMs,
            totalDurationMs: totalDurationMs,
            availableWidth: chartWidth
        )
        let isUserTiming = row.span.isUserTiming
        let barColor = statusColor(for: row.span.prominentStatus)

        return Button {
            selectedSpan = row.span
        } label: {
            HStack(spacing: BurinSpacing.sm) {
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(BurinColors.surfaceChrome)
                        .frame(width: chartWidth, height: 16)

                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(barColor.opacity(isUserTiming ? 0.45 : 1.0))
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(
                                    barColor,
                                    style: isUserTiming
                                        ? StrokeStyle(lineWidth: 1, dash: [3, 2])
                                        : StrokeStyle(lineWidth: 0)
                                )
                        )
                        .frame(width: width, height: 16)
                        .offset(x: offset)
                }

                HStack(spacing: BurinSpacing.xs) {
                    Text(row.span.name)
                        .font(.burin(BurinFontSize.body, weight: .medium))
                        .lineLimit(1)
                        .padding(.leading, CGFloat(row.depth) * 12)

                    if isUserTiming {
                        Text("USER")
                            .font(.burin(BurinFontSize.micro, weight: .semibold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(BurinColors.surfaceChrome)
                            .clipShape(Capsule())
                            .foregroundColor(.secondary)
                            .help("Pipeline-authored std/timing span")
                    }

                    Spacer(minLength: 0)

                    Text(SpanWaterfallMath.formattedDuration(row.span.prominentDurationMs))
                        .font(.burin(BurinFontSize.micro, design: .monospaced))
                        .foregroundColor(.secondary)

                    statusBadge(for: row.span.prominentStatus)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(row.span.name), \(SpanWaterfallMath.formattedDuration(row.span.prominentDurationMs))")
    }

    private func statusBadge(for status: String) -> some View {
        Text(status.uppercased())
            .font(.burin(BurinFontSize.micro, weight: .semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(statusColor(for: status).opacity(0.18))
            .foregroundColor(statusColor(for: status))
            .clipShape(Capsule())
    }

    private func statusColor(for status: String) -> Color {
        switch status.lowercased() {
        case "ok", "completed", "succeeded", "success":
            return .green
        case "error", "failed", "cancelled":
            return .red
        case "timeout", "timed_out":
            return .orange
        default:
            return .secondary
        }
    }
}

private struct SpanAttributeSheet: View {
    let span: SpanSummary

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BurinSpacing.md) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: BurinSpacing.xs) {
                        Text(span.name)
                            .font(.burin(BurinFontSize.headline, weight: .semibold))
                        Text(SpanWaterfallMath.formattedDuration(span.prominentDurationMs))
                            .font(.burin(BurinFontSize.body))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Text(span.prominentStatus.uppercased())
                        .font(.burin(BurinFontSize.micro, weight: .semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(BurinColors.surfaceSubtle)
                        .clipShape(Capsule())
                }

                if !span.harnAttributes.isEmpty {
                    attributeSection(String(localized: "Harn"), values: span.harnAttributes)
                }

                if !span.llmAttributes.isEmpty {
                    attributeSection(String(localized: "LLM call"), values: span.llmAttributes)
                }

                if !span.events.isEmpty {
                    eventsSection(events: span.events)
                }

                attributeSection(String(localized: "Attributes"), values: span.remainingAttributes)

                VStack(alignment: .leading, spacing: BurinSpacing.sm) {
                    Text("Raw JSON")
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                    OtelJSONTreeView(value: .object(span.attributes))
                        .padding(BurinSpacing.sm)
                        .background(BurinColors.surfaceSubtle)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            .padding()
        }
        .frame(minWidth: 520, minHeight: 420)
    }

    private func attributeSection(_ title: String, values: [String: JSONValue]) -> some View {
        VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            Text(title)
                .font(.burin(BurinFontSize.body, weight: .semibold))
            OtelJSONTreeView(value: .object(values))
                .padding(BurinSpacing.sm)
                .background(BurinColors.surfaceSubtle)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private func eventsSection(events: [SpanEventSummary]) -> some View {
        VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            Text("Events")
                .font(.burin(BurinFontSize.body, weight: .semibold))
            VStack(alignment: .leading, spacing: BurinSpacing.xs) {
                ForEach(Array(events.enumerated()), id: \.offset) { _, event in
                    HStack(alignment: .firstTextBaseline, spacing: BurinSpacing.sm) {
                        Text("+\(event.offsetMs) ms")
                            .font(.burin(BurinFontSize.micro, design: .monospaced))
                            .foregroundColor(.secondary)
                            .frame(width: 72, alignment: .trailing)
                        VStack(alignment: .leading, spacing: BurinSpacing.xxs) {
                            Text(event.name)
                                .font(.burin(BurinFontSize.body, weight: .medium))
                            if !event.attributes.isEmpty {
                                OtelJSONTreeView(value: .object(event.attributes))
                            }
                        }
                    }
                }
            }
            .padding(BurinSpacing.sm)
            .background(BurinColors.surfaceSubtle)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
}

private struct OtelJSONTreeView: View {
    let value: JSONValue
    var rootLabel: String?

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.xxs) {
            switch value {
            case .object(let object):
                ForEach(object.keys.sorted(), id: \.self) { key in
                    jsonRow(label: key, value: object[key] ?? .null)
                }
            case .array(let array):
                ForEach(Array(array.enumerated()), id: \.offset) { index, item in
                    jsonRow(label: "[\(index)]", value: item)
                }
            default:
                jsonLeaf(label: rootLabel, value: value)
            }
        }
    }

    @ViewBuilder
    private func jsonRow(label: String, value: JSONValue) -> some View {
        switch value {
        case .object, .array:
            DisclosureGroup {
                OtelJSONTreeView(value: value)
                    .padding(.leading, BurinSpacing.sm)
            } label: {
                Text(label)
                    .font(.burin(BurinFontSize.body, weight: .medium))
            }
        default:
            jsonLeaf(label: label, value: value)
        }
    }

    private func jsonLeaf(label: String?, value: JSONValue) -> some View {
        HStack(alignment: .top, spacing: BurinSpacing.xs) {
            if let label {
                Text(label)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .foregroundColor(.secondary)
            }
            Text(renderedLeaf(value))
                .font(.burin(BurinFontSize.body, design: .monospaced))
                .textSelection(.enabled)
        }
    }

    private func renderedLeaf(_ value: JSONValue) -> String {
        switch value {
        case .string(let text):
            return text
        case .number(let number):
            if number.rounded() == number {
                return String(Int64(number))
            }
            return String(number)
        case .bool(let bool):
            return bool ? "true" : "false"
        case .null:
            return "null"
        case .object, .array:
            return value.prettyText
        }
    }
}

#Preview {
    OtelWaterfallView(spans: [
        SpanSummary(
            spanID: "1",
            parentSpanID: nil,
            name: "ingest",
            startMs: 0,
            endMs: 120,
            status: "ok",
            attributes: [
                "result.status": .string("ok"),
                "harn.kind": .string("pipeline")
            ]
        ),
        SpanSummary(
            spanID: "2",
            parentSpanID: "1",
            name: "dispatch",
            startMs: 24,
            endMs: 96,
            status: "ok",
            attributes: [
                "result.status": .string("ok"),
                "harn.kind": .string("dispatch")
            ]
        ),
        SpanSummary(
            spanID: "3",
            parentSpanID: "2",
            name: "handler",
            startMs: 34,
            endMs: 88,
            status: "ok",
            attributes: [
                "result.status": .string("ok"),
                "llm.model": .string("gpt-5.4"),
                "result.duration_ms": .number(54)
            ]
        ),
        SpanSummary(
            spanID: "4",
            parentSpanID: "3",
            name: "downstream call",
            startMs: 50,
            endMs: 70,
            status: "unset",
            attributes: [
                "http.method": .string("POST"),
                "http.url": .string("https://api.example.com/tasks")
            ]
        ),
        SpanSummary(
            spanID: "5",
            parentSpanID: "2",
            name: "burin.reflection.write_run_reflection",
            startMs: 96,
            endMs: 118,
            status: "ok",
            attributes: [
                "result.status": .string("ok"),
                "harn.kind": .string("user_timing"),
                "lessons_added": .number(2)
            ],
            events: [
                SpanEventSummary(name: "llm.reflection.start", offsetMs: 1, attributes: [:]),
                SpanEventSummary(name: "llm.reflection.end", offsetMs: 15, attributes: ["ok": .bool(true)])
            ]
        )
    ])
    .frame(width: 700, height: 260)
    .padding()
}
