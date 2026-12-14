//
//  DebugMetadataPane.swift
//  burin
//
//  Lists per-LLM-call telemetry for the active Harn debug session: model,
//  provider, tokens, cost, latency, tool-call count and cumulative time.
//

import SwiftUI
import BurinCore

struct DebugMetadataPane: View {
    @ObservedObject var debugManager: DebugManager
    @ObservedObject private var sessionRegistry = HarnSessionRegistry.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            activeSessionRow
            if rows.isEmpty {
                emptyState
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { entry in
                        row(entry)
                        if entry.id != rows.last?.id {
                            Divider().opacity(0.2)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 8)
    }

    /// Always-visible row showing the model/provider the debugged
    /// script is configured to use, even before any LLM call has fired.
    /// Pulled from the active HarnSessionRegistry entry so it reflects
    /// the actual env handed to harn-dap (not the IDE-wide default).
    @ViewBuilder
    private var activeSessionRow: some View {
        if let entry = sessionRegistry.entries.first(where: { $0.id == debugManager.activeDebugSessionId }),
           entry.model != nil || entry.provider != nil {
            HStack(spacing: 4) {
                Image(systemName: "cpu")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                Text(entry.model ?? "—")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                Text(entry.provider ?? "—")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.vertical, 3)
        }
    }

    private var rows: [LLMCallMetadata] {
        guard let id = debugManager.activeDebugSessionId,
              let list = debugManager.llmCallMetadata[id] else {
            return []
        }
        return list.reversed()
    }

    private var header: some View {
        HStack(spacing: 5) {
            Image(systemName: "gauge.with.needle")
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.secondary)
            Text("LLM metadata")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.primary.opacity(0.85))
            Spacer()
            if let totals = totals {
                Text(totals)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private var emptyState: some View {
        Text("No LLM calls yet.")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .padding(12)
    }

    private var totals: String? {
        guard !rows.isEmpty else { return nil }
        let tokens = rows.compactMap { ($0.promptTokens ?? 0) + ($0.completionTokens ?? 0) }.reduce(0, +)
        let cost = rows.compactMap(\.costUSD).reduce(0, +)
        return String(format: "Σ %d tok, $%.4f", tokens, cost)
    }

    private func row(_ entry: LLMCallMetadata) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(entry.model)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                Spacer()
                Text(timeString(entry.timestamp))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                if let phase = entry.phase, !phase.isEmpty {
                    Text(phase)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                if let total = entry.totalLatencyMs {
                    Label("\(total)ms", systemImage: "clock")
                        .labelStyle(.titleOnly)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                if let pt = entry.promptTokens, let ct = entry.completionTokens {
                    Text("\(pt)→\(ct)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                if let cost = entry.costUSD, cost > 0 {
                    Text(String(format: "$%.4f", cost))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                if entry.toolCallCount > 0 {
                    Text("\(entry.toolCallCount) tools")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    private func timeString(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return fmt.string(from: date)
    }
}
