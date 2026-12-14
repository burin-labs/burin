//
//  TriggerFlowControlCard.swift
//  burin
//

import SwiftUI

struct TriggerFlowControlCard: View {
    let trigger: HarnTriggerSummary
    @State private var isShowingAllQueueKeys = false

    private let placeholder = "—"

    private var flowControl: HarnTriggerFlowControl? { trigger.flowControl }

    private var queueDepthRows: [HarnTriggerQueueDepth]? {
        flowControl?.sortedQueueDepthByKey
    }

    private var topQueueDepthRows: [HarnTriggerQueueDepth]? {
        queueDepthRows.map { Array($0.prefix(5)) }
    }

    private var remainingQueueKeyCount: Int {
        max(0, (queueDepthRows?.count ?? 0) - 5)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center) {
                Text("Flow Control")
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                Spacer()
                Text(displayMode(flowControl?.mode))
                    .font(.burin(BurinFontSize.micro, weight: .semibold))
                    .foregroundColor(flowControl?.mode == nil ? .secondary : BurinColors.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        Capsule(style: .continuous)
                            .fill(flowControl?.mode == nil ? BurinColors.surfaceSubtle : BurinColors.accentWash)
                    )
            }

            VStack(alignment: .leading, spacing: 8) {
                flowSettingRow(label: String(localized: "Throttle"), value: flowControl?.throttleExpression)
                flowSettingRow(label: String(localized: "Rate limit"), value: flowControl?.rateLimitExpression)
                flowSettingRow(label: String(localized: "Debounce"), value: flowControl?.debounceExpression)
                flowSettingRow(label: String(localized: "Singleton"), value: flowControl?.singletonExpression)
                flowSettingRow(label: String(localized: "Batch"), value: flowControl?.batchExpression)
                flowSettingRow(label: String(localized: "Priority"), value: flowControl?.priorityExpression)
                flowSettingRow(label: String(localized: "Max concurrent"), value: flowControl?.maxConcurrent.map(String.init))
            }

            progressMetricRow(
                label: String(localized: "Concurrency"),
                value: flowControl?.maxConcurrent.map { "\(trigger.inFlight) / \($0)" } ?? "\(trigger.inFlight) / \(placeholder)",
                current: Double(trigger.inFlight),
                total: flowControl?.maxConcurrent.map(Double.init),
                approximate: false
            )

            queueDepthSection

            progressMetricRow(
                label: String(localized: "Rate limit"),
                value: rateLimitValueText,
                current: flowControl?.rateLimitUtilization?.count.map(Double.init),
                total: flowControl?.rateLimitUtilization?.limit.map(Double.init),
                approximate: flowControl?.rateLimitUtilization?.isApproximate ?? false,
                subtitle: rateLimitWindowText
            )

            progressMetricRow(
                label: String(localized: "Cost budget"),
                value: costBudgetValueText,
                current: flowControl?.costBudget?.usedUSD,
                total: flowControl?.costBudget?.limitUSD,
                approximate: flowControl?.costBudget?.isApproximate ?? false
            )

            if flowControl?.usesApproximation == true {
                Text("Queue depth, rate-limit usage, or cost budget may be approximated from recent event-log activity.")
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.secondary)
            }
        }
        .padding(12)
        .background(BurinColors.surfaceSubtle)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .sheet(isPresented: $isShowingAllQueueKeys) {
            QueueDepthSheet(triggerID: trigger.id, rows: queueDepthRows ?? [])
        }
    }

    @ViewBuilder
    private var queueDepthSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Queue depth by key")
                    .font(.burin(BurinFontSize.micro, weight: .semibold))
                    .foregroundColor(.secondary)
                Spacer()
                if remainingQueueKeyCount > 0 {
                    Button("+\(remainingQueueKeyCount) more") {
                        isShowingAllQueueKeys = true
                    }
                    .buttonStyle(.plain)
                    .font(.burin(BurinFontSize.micro, weight: .medium))
                    .foregroundColor(BurinColors.accent)
                }
            }

            if let topQueueDepthRows {
                if topQueueDepthRows.isEmpty {
                    Text("No queued keys")
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                } else {
                    VStack(spacing: 0) {
                        ForEach(topQueueDepthRows) { row in
                            HStack(spacing: 8) {
                                Text(row.key)
                                    .font(.burin(BurinFontSize.body, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Text("\(row.depth)")
                                    .font(.burin(BurinFontSize.body, weight: .medium))
                            }
                            .padding(.vertical, 6)
                            if row.id != topQueueDepthRows.last?.id {
                                Divider()
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .background(BurinColors.surfaceChrome)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            } else {
                Text(placeholder)
                    .font(.burin(BurinFontSize.body))
            }
        }
    }

    @ViewBuilder
    private func flowSettingRow(label: String, value: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.burin(BurinFontSize.micro, weight: .semibold))
                .foregroundColor(.secondary)
                .frame(width: 92, alignment: .leading)
            Text(valueText(value))
                .font(.burin(BurinFontSize.body, design: .monospaced))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func progressMetricRow(
        label: String,
        value: String,
        current: Double?,
        total: Double?,
        approximate: Bool,
        subtitle: String? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(label)
                    .font(.burin(BurinFontSize.micro, weight: .semibold))
                    .foregroundColor(.secondary)
                Spacer()
                Text(value)
                    .font(.burin(BurinFontSize.body, weight: .medium))
            }
            if let subtitle {
                Text(subtitle)
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.secondary)
            }
            if let current, let total, total > 0 {
                ProgressView(value: min(current, total), total: total)
                    .progressViewStyle(.linear)
                    .tint(BurinColors.accent)
            } else {
                RoundedRectangle(cornerRadius: 999, style: .continuous)
                    .fill(BurinColors.border)
                    .frame(height: 6)
            }
            if approximate {
                Text("Approx from event log")
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.secondary)
            }
        }
    }

    private var rateLimitValueText: String {
        let countText = flowControl?.rateLimitUtilization?.count.map(String.init) ?? placeholder
        let limitText = flowControl?.rateLimitUtilization?.limit.map(String.init) ?? placeholder
        return "\(countText) / \(limitText)"
    }

    private var rateLimitWindowText: String? {
        guard let windowSeconds = flowControl?.rateLimitUtilization?.windowSeconds else { return nil }
        return "Last \(windowSeconds)s"
    }

    private var costBudgetValueText: String {
        let usedText = currencyText(flowControl?.costBudget?.usedUSD)
        let limitText = currencyText(flowControl?.costBudget?.limitUSD)
        return "\(usedText) / \(limitText)"
    }

    private func valueText(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return placeholder }
        return value
    }

    private func displayMode(_ mode: String?) -> String {
        guard let mode, !mode.isEmpty else { return placeholder }
        return mode.replacingOccurrences(of: "_", with: "-")
    }

    private func currencyText(_ value: Double?) -> String {
        guard let value else { return placeholder }
        return value.formatted(.currency(code: "USD"))
    }
}

private struct QueueDepthSheet: View {
    let triggerID: String
    let rows: [HarnTriggerQueueDepth]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Queue Depth by Key")
                .font(.burin(BurinFontSize.headline, weight: .semibold))
            Text(triggerID)
                .font(.burin(BurinFontSize.body, design: .monospaced))
                .foregroundColor(.secondary)

            List(rows) { row in
                HStack(spacing: 8) {
                    Text(row.key)
                        .font(.burin(BurinFontSize.body, design: .monospaced))
                    Spacer()
                    Text("\(row.depth)")
                        .font(.burin(BurinFontSize.body, weight: .medium))
                }
            }
            .listStyle(.inset)
        }
        .padding()
        .frame(minWidth: 480, minHeight: 360)
    }
}
