//
//  AuditTrailPanel.swift
//  burin
//
//  IDE audit-trail panel — surfaces tool-call rationale receipts.
//
//  Each row renders one `AuditReceipt` from `ReceiptStore` (which tails
//  `.burin/receipts/<session>.jsonl` and `.harn/receipts/<session>.jsonl`):
//    - SF Symbol for the tool kind
//    - Tool name + reason chip (free-form planner rationale)
//    - Status badge (ok / consent_denied / timeout / error / schema_violation)
//    - Duration, executor
//
//  Click expands a row to show:
//    - Audit layer chain ("consent → audit_log → with_required_reason")
//    - Raw audit dict pretty-printed
//
//  Anchoring: the design calls for ProvenanceMenu when it
//  exists, otherwise the right rail next to AgentToolCallGroupView. Since
//  ProvenanceMenu is still in flight, this panel is wired beside the tool-call
//  group in `AgentModeView+Subviews.swift`.
//

import BurinCore
import SwiftUI

// MARK: - AuditTrailPanel

/// Top-level audit panel. Bound to a `ReceiptStore` and optionally a
/// session filter; the empty state renders a friendly placeholder.
struct AuditTrailPanel: View {

    @ObservedObject var store: ReceiptStore

    /// Optional filter — when non-nil, only receipts for this session
    /// are rendered.
    let sessionId: String?

    @State private var expandedReceiptId: String?

    init(store: ReceiptStore, sessionId: String? = nil) {
        self.store = store
        self.sessionId = sessionId
    }

    private var visibleReceipts: [AuditReceipt] {
        guard let sessionId = sessionId else { return store.receipts }
        return store.receipts(for: sessionId)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            Divider()
            if visibleReceipts.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(visibleReceipts) { receipt in
                            AuditTrailRow(
                                receipt: receipt,
                                isExpanded: expandedReceiptId == receipt.id,
                                onToggle: {
                                    withAnimation(.easeInOut(duration: 0.15)) {
                                        if expandedReceiptId == receipt.id {
                                            expandedReceiptId = nil
                                        } else {
                                            expandedReceiptId = receipt.id
                                        }
                                    }
                                }
                            )
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .padding(12)
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityIdentifier("AuditTrailPanel")
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.text.magnifyingglass")
                .foregroundColor(.accentColor)
            Text("Audit trail")
                .font(.headline)
            Spacer()
            Text("Actions: \(visibleReceipts.count)")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Spacer(minLength: 8)
            Image(systemName: "tray")
                .font(.system(size: 28))
                .foregroundColor(.secondary)
            Text("Nothing recorded yet")
                .font(.subheadline)
                .foregroundColor(.secondary)
            Text("A record of each action appears here as the agent works.")
                .font(.caption)
                .foregroundColor(.secondary.opacity(0.7))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)
            Spacer(minLength: 8)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .accessibilityIdentifier("AuditTrailPanel.EmptyState")
    }
}

// MARK: - Row

struct AuditTrailRow: View {

    let receipt: AuditReceipt
    let isExpanded: Bool
    let onToggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(action: onToggle) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .frame(width: 10)

                    Image(systemName: symbolName(for: receipt.kind))
                        .font(.system(size: 12))
                        .foregroundColor(.accentColor)
                        .frame(width: 14)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(receipt.toolName)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(.primary)

                            StatusBadge(status: receipt.status)

                            if let executor = receipt.executor {
                                ExecutorBadge(executor: executor)
                            }

                            Spacer()

                            DurationLabel(ms: receipt.durationMs)
                        }

                        if let reason = receipt.reason, !reason.isEmpty {
                            ReasonChip(text: reason)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("AuditTrailRow.\(receipt.id)")

            if isExpanded {
                expandedDetail
                    .padding(.leading, 32)
                    .padding(.trailing, 8)
                    .padding(.bottom, 8)
            }
        }
        .background(rowBackground)
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private var rowBackground: Color {
        switch receipt.status {
        case .ok:
            return Color.clear
        case .schemaViolation, .error, .timeout:
            return Color.red.opacity(0.05)
        case .consentDenied:
            return Color.orange.opacity(0.06)
        }
    }

    private var expandedDetail: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !receipt.auditLayers.isEmpty {
                HStack(spacing: 4) {
                    Text("Layers:")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Text(receipt.auditLayers.joined(separator: " → "))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.primary.opacity(0.8))
                }
            }

            if let errorCategory = receipt.errorCategory {
                HStack(spacing: 4) {
                    Text("Error:")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Text(errorCategory)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.red)
                }
            }

            HStack(spacing: 4) {
                Text("Emitted:")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Text(receipt.emittedAt)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary)
            }

            if let model = receipt.model {
                HStack(spacing: 4) {
                    Text("Model:")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Text("\(receipt.provider ?? "?")/\(model)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                }
            }

            Text("Audit dict")
                .font(.caption2.weight(.semibold))
                .foregroundColor(.secondary)
                .padding(.top, 2)
            Text(receipt.audit.displayString)
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(.primary.opacity(0.85))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
                .background(Color.secondary.opacity(0.06))
                .continuousCornerRadius(BurinCornerRadius.xs)
        }
        .accessibilityIdentifier("AuditTrailRow.\(receipt.id).Detail")
    }

    private func symbolName(for kind: String?) -> String {
        switch kind {
        case "read": return "doc.text"
        case "edit": return "pencil"
        case "delete": return "trash"
        case "move": return "arrow.right.doc.on.clipboard"
        case "search": return "magnifyingglass"
        case "execute": return "terminal"
        case "think": return "bubble.left.and.bubble.right"
        case "fetch": return "arrow.down.circle"
        default: return "wrench.and.screwdriver"
        }
    }
}

// MARK: - Subviews

private struct StatusBadge: View {
    let status: HarnToolCallReceiptStatus

    var body: some View {
        Text(label)
            .font(.system(size: 9, weight: .semibold))
            .foregroundColor(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(color)
            .continuousCornerRadius(BurinCornerRadius.xxs)
            .accessibilityLabel("Status: \(label)")
    }

    private var label: String {
        switch status {
        case .ok: return String(localized: "OK")
        case .schemaViolation: return String(localized: "SCHEMA")
        case .consentDenied: return String(localized: "DENIED")
        case .timeout: return String(localized: "TIMEOUT")
        case .error: return String(localized: "ERROR")
        }
    }

    private var color: Color {
        switch status {
        case .ok: return .green
        case .schemaViolation: return .red
        case .consentDenied: return .orange
        case .timeout: return .yellow
        case .error: return .red
        }
    }
}

private struct ExecutorBadge: View {
    let executor: HarnToolCallReceiptExecutor

    var body: some View {
        Text(label)
            .font(.system(size: 9, weight: .medium))
            .foregroundColor(.secondary)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Color.secondary.opacity(0.12))
            .continuousCornerRadius(BurinCornerRadius.xxs)
    }

    private var label: String {
        switch executor {
        case .harn: return String(localized: "harn")
        case .hostBridge: return String(localized: "host")
        case .mcpServer: return String(localized: "mcp")
        case .providerNative: return String(localized: "native")
        }
    }
}

private struct DurationLabel: View {
    let ms: Int

    var body: some View {
        Text(formatted)
            .font(.system(size: 10, design: .monospaced))
            .foregroundColor(.secondary)
    }

    private var formatted: String {
        if ms < 1000 { return "\(ms)ms" }
        let seconds = Double(ms) / 1000.0
        return String(format: "%.1fs", seconds)
    }
}

private struct ReasonChip: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundColor(.secondary)
            .lineLimit(2)
            .truncationMode(.tail)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.accentColor.opacity(0.08))
            .continuousCornerRadius(BurinCornerRadius.xs)
            .accessibilityLabel("Reason: \(text)")
    }
}
