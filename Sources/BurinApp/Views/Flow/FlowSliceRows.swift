//
//  FlowSliceRows.swift
//  burin
//
//  Row renderers shared by FlowSliceDetailView for invariant verdicts,
//  required-test status, approval-chain entries, and receipts.
//

import SwiftUI
import AppKit
import CollaborationEngine

// MARK: - Invariant row

struct FlowSliceInvariantRow: View {
    let result: FlowInvariantResult

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.xxs) {
            HStack(alignment: .top, spacing: BurinSpacing.xsm) {
                verdictBadge
                VStack(alignment: .leading, spacing: 2) {
                    Text(result.title)
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                    if let message = result.message, !message.isEmpty {
                        Text(message)
                            .font(.burin(BurinFontSize.caption))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let confidence = result.confidence {
                        Text(String(format: "confidence %.0f%%", confidence * 100))
                            .font(.burin(BurinFontSize.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                    if let directory = result.directoryPath, !directory.isEmpty {
                        Text(directory)
                            .font(.burin(BurinFontSize.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer()
            }
            if !result.evidence.isEmpty {
                evidenceList
            }
        }
        .padding(BurinSpacing.xsm)
        .background(BurinColors.surfaceTint)
        .continuousCornerRadius(BurinCornerRadius.md)
    }

    private var verdictBadge: some View {
        Text(verdictLabel)
            .font(.burin(BurinFontSize.caption, weight: .bold))
            .foregroundColor(.white)
            .padding(.horizontal, BurinSpacing.xsm)
            .padding(.vertical, 2)
            .background(verdictTint)
            .continuousCornerRadius(BurinCornerRadius.xs)
    }

    private var verdictLabel: String {
        switch result.verdict {
        case .allow: return L10n.FlowSliceReview.verdictAllow
        case .warn: return L10n.FlowSliceReview.verdictWarn
        case .block: return L10n.FlowSliceReview.verdictBlock
        case .requireApproval: return L10n.FlowSliceReview.verdictRequireApproval
        }
    }

    private var verdictTint: Color {
        switch result.verdict {
        case .allow: return Color.green
        case .warn: return Color.orange
        case .block: return Color.red
        case .requireApproval: return BurinColors.accent
        }
    }

    private var evidenceList: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(result.evidence.enumerated()), id: \.offset) { _, evidence in
                evidenceRow(evidence)
            }
        }
        .padding(.leading, BurinSpacing.lg)
    }

    @ViewBuilder
    private func evidenceRow(_ evidence: FlowInvariantEvidence) -> some View {
        switch evidence {
        case .atom(let atomId):
            HStack(spacing: BurinSpacing.xs) {
                Image(systemName: "atom")
                    .foregroundColor(.secondary)
                Text("\(L10n.FlowSliceReview.evidenceAtom): \(atomId.prefix(12))…")
                    .font(.burin(BurinFontSize.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                Spacer()
            }
        case .citation(let url, let title):
            HStack(spacing: BurinSpacing.xs) {
                Image(systemName: "link")
                    .foregroundColor(.secondary)
                Button(action: {
                    if let url = URL(string: url) {
                        NSWorkspace.shared.open(url)
                    }
                }, label: {
                    Text(title ?? url)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(BurinColors.accent)
                        .underline()
                })
                .buttonStyle(.plain)
                Spacer()
            }
        case .text(let message):
            HStack(spacing: BurinSpacing.xs) {
                Image(systemName: "text.bubble")
                    .foregroundColor(.secondary)
                Text(message)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.primary)
                Spacer()
            }
        }
    }
}

// MARK: - Required test row

struct FlowSliceTestRow: View {
    let test: FlowSliceRequiredTest

    var body: some View {
        HStack(spacing: BurinSpacing.xsm) {
            Image(systemName: statusSymbol)
                .foregroundColor(statusTint)
                .frame(width: 16)
            Text(test.name)
                .font(.burin(BurinFontSize.body))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if let durationMs = test.durationMs {
                Text("\(durationMs)ms")
                    .font(.burin(BurinFontSize.caption, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            Text(statusLabel)
                .font(.burin(BurinFontSize.caption, weight: .semibold))
                .foregroundColor(statusTint)
        }
        .padding(.horizontal, BurinSpacing.xsm)
        .padding(.vertical, BurinSpacing.xxs)
        .background(BurinColors.surfaceTint.opacity(0.6))
        .continuousCornerRadius(BurinCornerRadius.sm)
        .help(test.message ?? "")
    }

    private var statusSymbol: String {
        switch test.status {
        case .pending: return "circle.dotted"
        case .running: return "circle.dashed"
        case .passed: return "checkmark.circle.fill"
        case .failed, .error: return "xmark.octagon.fill"
        case .skipped: return "minus.circle"
        }
    }

    private var statusTint: Color {
        switch test.status {
        case .pending, .running: return .secondary
        case .passed: return Color.green
        case .failed, .error: return Color.red
        case .skipped: return Color.gray
        }
    }

    private var statusLabel: String {
        switch test.status {
        case .pending: return L10n.FlowSliceReview.testStatusPending
        case .running: return L10n.FlowSliceReview.testStatusRunning
        case .passed: return L10n.FlowSliceReview.testStatusPassed
        case .failed: return L10n.FlowSliceReview.testStatusFailed
        case .skipped: return L10n.FlowSliceReview.testStatusSkipped
        case .error: return L10n.FlowSliceReview.testStatusError
        }
    }
}

// MARK: - Approval row

struct FlowSliceApprovalRow: View {
    let entry: FlowApprovalEntry

    var body: some View {
        HStack(alignment: .top, spacing: BurinSpacing.xsm) {
            Image(systemName: roleSymbol)
                .foregroundColor(decisionTint)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: BurinSpacing.xs) {
                    Text(entry.principal)
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                    if let persona = entry.persona, !persona.isEmpty {
                        Text("\(persona)")
                            .font(.burin(BurinFontSize.caption))
                            .foregroundColor(.secondary)
                    }
                    Text(entry.role.rawValue)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, BurinSpacing.xs)
                        .padding(.vertical, 1)
                        .background(BurinColors.surfaceSubtle)
                        .continuousCornerRadius(BurinCornerRadius.xs)
                }
                if let comment = entry.comment, !comment.isEmpty {
                    Text(comment)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(entry.timestamp)
                    .font(.burin(BurinFontSize.caption, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            Spacer()
            Text(entry.decision.rawValue.replacingOccurrences(of: "_", with: " "))
                .font(.burin(BurinFontSize.caption, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, BurinSpacing.xs)
                .padding(.vertical, 1)
                .background(decisionTint)
                .continuousCornerRadius(BurinCornerRadius.xs)
        }
        .padding(BurinSpacing.xsm)
        .background(BurinColors.surfaceTint)
        .continuousCornerRadius(BurinCornerRadius.md)
    }

    private var roleSymbol: String {
        switch entry.role {
        case .author: return "person.crop.square"
        case .captain: return "ferry"
        case .archivist: return "archivebox"
        case .fixer: return "wrench.and.screwdriver"
        case .reviewer: return "eye"
        case .human: return "person.fill"
        }
    }

    private var decisionTint: Color {
        switch entry.decision {
        case .pending: return .secondary
        case .accepted: return Color.green
        case .changesRequested: return Color.orange
        case .deferred: return Color.gray
        case .blocked: return Color.red
        case .dismissed: return Color.secondary
        }
    }
}

// MARK: - Receipt row

struct FlowSliceReceiptRow: View {
    let receipt: FlowReceipt

    var body: some View {
        HStack(spacing: BurinSpacing.xsm) {
            Image(systemName: statusSymbol)
                .foregroundColor(statusTint)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: BurinSpacing.xs) {
                    Text(receipt.label)
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                    Text(receipt.kind)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, BurinSpacing.xs)
                        .padding(.vertical, 1)
                        .background(BurinColors.surfaceSubtle)
                        .continuousCornerRadius(BurinCornerRadius.xs)
                }
                if let summary = receipt.summary, !summary.isEmpty {
                    Text(summary)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                }
                Text(receipt.timestamp)
                    .font(.burin(BurinFontSize.caption, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            Spacer()
            if let detail = receipt.detailURL, let url = URL(string: detail) {
                Button(action: { NSWorkspace.shared.open(url) }, label: {
                    Image(systemName: "arrow.up.right.square")
                })
                .buttonStyle(.plain)
            }
        }
        .padding(BurinSpacing.xsm)
        .background(BurinColors.surfaceTint)
        .continuousCornerRadius(BurinCornerRadius.md)
    }

    private var statusSymbol: String {
        switch receipt.status {
        case .pass: return "checkmark.seal"
        case .warn: return "exclamationmark.triangle"
        case .fail: return "xmark.octagon"
        case .info: return "info.circle"
        }
    }

    private var statusTint: Color {
        switch receipt.status {
        case .pass: return Color.green
        case .warn: return Color.orange
        case .fail: return Color.red
        case .info: return BurinColors.accent
        }
    }
}
