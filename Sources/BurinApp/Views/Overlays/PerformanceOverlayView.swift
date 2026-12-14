//
//  PerformanceOverlayView.swift
//  burin
//
//  Developer-facing HUD that displays RAM/CPU usage, LSP server status,
//  tree-sitter parse times, widget lifecycle state, canvas frame pacing,
//  and agent token consumption.
//
//  Toggled via View → Show Performance Overlay (⌥⌘P) and persisted in
//  UserDefaults. The overlay is intentionally compact and draggable so it
//  can sit out of the way while you work.
//

import SwiftUI
import BurinCore

struct PerformanceOverlayView: View {
    @ObservedObject var monitor: PerformanceMonitorService
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            Divider().opacity(0.4)
            resourceRow
            Divider().opacity(0.4)
            widgetSection
            Divider().opacity(0.4)
            canvasSection
            Divider().opacity(0.4)
            lspSection
            Divider().opacity(0.4)
            parseSection
            Divider().opacity(0.4)
            tokenSection
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(width: 320, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.primary.opacity(0.15), lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
        .accessibilityIdentifier("performance-overlay")
    }

    // MARK: - Sections

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "speedometer")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(BurinColors.accent)
            Text("Performance")
                .font(.burin(BurinFontSize.label, weight: .semibold))
                .foregroundColor(.primary)
            Spacer()
            Button(action: { monitor.resetParseStats() }, label: {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            })
            .buttonStyle(.plain)
            .help("Reset parse-time samples")

            Button(action: onClose, label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.secondary)
            })
            .buttonStyle(.plain)
            .help("Hide overlay (⌥⌘P)")
        }
    }

    private var resourceRow: some View {
        HStack(spacing: 14) {
            metric(label: String(localized: "RAM"), value: formatBytes(monitor.snapshot.resource.residentBytes), icon: "memorychip")
            metric(label: String(localized: "CPU"), value: String(format: "%.0f%%", monitor.snapshot.resource.cpuPercent), icon: "cpu")
        }
    }

    private var lspSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionHeader(String(localized: "LSP servers"))
            if monitor.snapshot.lspStatuses.isEmpty {
                emptyRow(String(localized: "No language servers running"))
            } else {
                ForEach(monitor.snapshot.lspStatuses) { status in
                    HStack(spacing: 6) {
                        Circle()
                            .fill(status.isRunning ? Color.green : Color.red)
                            .frame(width: 6, height: 6)
                        Text(status.language)
                            .font(.burin(BurinFontSize.caption, weight: .medium))
                            .foregroundColor(.primary)
                        Spacer()
                        Text(status.isRunning ? "running" : "stopped")
                            .font(.burin(BurinFontSize.caption))
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    private var widgetSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionHeader(String(localized: "Home widgets"))
            HStack {
                Text("Active / cap")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                Spacer()
                Text(widgetBudgetLabel)
                    .font(.burin(BurinFontSize.caption, weight: .medium))
                    .foregroundColor(widgetBudgetColor)
            }
            HStack {
                Text("Home / panel")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                Spacer()
                Text(widgetVisibilityLabel)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }
            HStack {
                Text("Web process count")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                Spacer()
                Text(monitor.snapshot.widgetRuntime.webProcessCount.map(String.init) ?? "n/a")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }
            if monitor.snapshot.widgetRuntime.entries.isEmpty {
                emptyRow(String(localized: "No widget runtimes"))
            } else {
                ForEach(monitor.snapshot.widgetRuntime.entries.prefix(3)) { entry in
                    HStack(spacing: 6) {
                        Circle()
                            .fill(widgetStateColor(entry.state))
                            .frame(width: 6, height: 6)
                        Text(entry.widgetID)
                            .font(.burin(BurinFontSize.caption, weight: .medium))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Text(entry.state.rawValue)
                            .font(.burin(BurinFontSize.caption))
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    private var canvasSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionHeader(String(localized: "Canvas frames"))
            if monitor.snapshot.canvasFrames.sampleCount == 0 {
                emptyRow(String(localized: "No canvas frames recorded"))
            } else {
                HStack {
                    Text("Samples / slow")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(canvasSampleLabel)
                        .font(.burin(BurinFontSize.caption, weight: .medium))
                        .foregroundColor(.primary)
                }
                HStack {
                    Text("Last / p95")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(canvasTimingLabel)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(parseColor(monitor.snapshot.canvasFrames.p95Seconds))
                }
            }
        }
    }

    private var parseSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionHeader(String(localized: "Tree-sitter parses"))
            if monitor.snapshot.parseStats.isEmpty {
                emptyRow(String(localized: "No parses recorded yet"))
            } else {
                ForEach(monitor.snapshot.parseStats.prefix(4), id: \.language) { stat in
                    parseRow(stat)
                }
            }
        }
    }

    private func parseRow(_ stat: ParseLanguageStats) -> some View {
        HStack(spacing: 8) {
            Text(stat.language)
                .font(.burin(BurinFontSize.caption, weight: .medium))
                .frame(width: 36, alignment: .leading)
                .foregroundColor(.primary)
            Text("\(stat.sampleCount) ×")
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.secondary)
                .frame(width: 36, alignment: .trailing)
            Spacer()
            Text("p50 \(formatMs(stat.p50Seconds))")
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.secondary)
            Text("p95 \(formatMs(stat.p95Seconds))")
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(parseColor(stat.p95Seconds))
        }
    }

    private var tokenSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionHeader(String(localized: "Agent tokens"))
            HStack {
                Text("Session in / out")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                Spacer()
                Text(sessionTokenLabel)
                    .font(.burin(BurinFontSize.caption, weight: .medium))
                    .foregroundColor(.primary)
            }
            HStack {
                Text("Cache read / write")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                Spacer()
                Text(cacheTokenLabel)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }
            HStack {
                Text("Requests, cost")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                Spacer()
                Text(requestCostLabel)
                    .font(.burin(BurinFontSize.caption, weight: .medium))
                    .foregroundColor(.primary)
            }
            HStack {
                Text("Harn sessions live / total")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                Spacer()
                Text("\(monitor.snapshot.harnSessions.liveCount) / \(monitor.snapshot.harnSessions.totalCount)")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }
            if !monitor.snapshot.tokens.perModelTopUsage.isEmpty {
                ForEach(monitor.snapshot.tokens.perModelTopUsage) { row in
                    HStack {
                        Text(row.modelId)
                            .font(.burin(BurinFontSize.caption))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Text("\(formatTokens(row.inputTokens + row.outputTokens))")
                            .font(.burin(BurinFontSize.caption))
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func sectionHeader(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.burin(BurinFontSize.micro, weight: .semibold))
            .foregroundColor(.secondary)
            .tracking(0.5)
    }

    private func metric(label: String, value: String, icon: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundColor(BurinColors.accent)
            VStack(alignment: .leading, spacing: 0) {
                Text(label)
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.secondary)
                Text(value)
                    .font(.burin(BurinFontSize.label, weight: .semibold).monospacedDigit())
                    .foregroundColor(.primary)
            }
        }
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.caption))
            .foregroundColor(.secondary)
            .italic()
    }

    private func parseColor(_ seconds: Double) -> Color {
        switch seconds {
        case ..<0.020: return .green
        case ..<0.080: return .yellow
        default: return .red
        }
    }

    private var widgetBudgetColor: Color {
        let runtime = monitor.snapshot.widgetRuntime
        if runtime.activeWidgetCount > runtime.maxActiveWidgetInstances {
            return .red
        }
        if runtime.activeWidgetCount == runtime.maxActiveWidgetInstances,
           runtime.maxActiveWidgetInstances > 0 {
            return .orange
        }
        return .primary
    }

    private var widgetBudgetLabel: String {
        let runtime = monitor.snapshot.widgetRuntime
        return "\(runtime.activeWidgetCount) / \(runtime.maxActiveWidgetInstances)"
    }

    private var widgetVisibilityLabel: String {
        let runtime = monitor.snapshot.widgetRuntime
        let home = runtime.isHomeVisible ? "visible" : "hidden"
        let panel = runtime.isWidgetPanelVisible ? "visible" : "hidden"
        return "\(home) / \(panel)"
    }

    private var canvasSampleLabel: String {
        let frames = monitor.snapshot.canvasFrames
        return "\(frames.sampleCount) / \(frames.slowFrameCount)"
    }

    private var canvasTimingLabel: String {
        let frames = monitor.snapshot.canvasFrames
        return "\(formatMs(frames.lastSeconds)) / \(formatMs(frames.p95Seconds))"
    }

    private var sessionTokenLabel: String {
        let tokens = monitor.snapshot.tokens
        return "\(formatTokens(tokens.sessionInputTokens)) / \(formatTokens(tokens.sessionOutputTokens))"
    }

    private var cacheTokenLabel: String {
        let tokens = monitor.snapshot.tokens
        let read = tokens.sessionCacheReadTokens.map(formatTokens) ?? "n/a"
        let write = tokens.sessionCacheWriteTokens.map(formatTokens) ?? "n/a"
        return "\(read) / \(write)"
    }

    private var requestCostLabel: String {
        let tokens = monitor.snapshot.tokens
        return "\(tokens.sessionRequestCount) / \(formatUSD(tokens.sessionCostUSD))"
    }

    private func widgetStateColor(_ state: DashboardWidgetLifecycleState) -> Color {
        switch state {
        case .unloaded:
            return .secondary
        case .snapshot:
            return BurinColors.info
        case .loading:
            return .secondary
        case .active:
            return .green
        case .suspended:
            return .orange
        case .failed:
            return .red
        }
    }

    private func formatBytes(_ bytes: UInt64) -> String {
        let mb = Double(bytes) / 1_048_576.0
        if mb >= 1024 {
            return String(format: "%.1f GB", mb / 1024)
        }
        return String(format: "%.0f MB", mb)
    }

    private func formatMs(_ seconds: Double) -> String {
        let ms = seconds * 1000.0
        if ms >= 100 { return String(format: "%.0fms", ms) }
        if ms >= 10 { return String(format: "%.1fms", ms) }
        return String(format: "%.2fms", ms)
    }

    private func formatTokens(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        } else if count >= 1000 {
            return String(format: "%.1fK", Double(count) / 1000.0)
        }
        return "\(count)"
    }

    private func formatUSD(_ value: Double) -> String {
        if value == 0 { return "$0.00" }
        if value < 0.01 { return String(format: "$%.4f", value) }
        return String(format: "$%.2f", value)
    }
}
