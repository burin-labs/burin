//
//  MergeCaptainCards.swift
//  BurinApp
//
//  Card views for the Merge Captain Supervision pane: PR cards,
//  pending-approval cards, repair-worker cards, final-receipt cards.
//  All cards consume the `MergeReceipt` types defined in the sibling
//  `Services/MergeCaptain/MergeCaptainTypes.swift` so adding a new field
//  upstream lights up automatically when we widen the renderer. Those
//  types decode the `merge_captain.supervision_envelope` JSON the
//  `captain/supervise.harn` pipeline emits.
//

import SwiftUI
import BurinCore

struct MergeCaptainPRCard: View {
    let receipt: MergeReceipt

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                stateBadge
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("#\(receipt.prNumber)")
                            .font(.burin(BurinFontSize.body, weight: .semibold))
                            .foregroundColor(.secondary)
                        Text(receipt.prTitle)
                            .font(.burin(BurinFontSize.body, weight: .semibold))
                    }
                    Text(receipt.classification.reason)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                }
                Spacer()
                approvalBadge
            }
            actionRow
            metadataRow
            if !receipt.checksObserved.isEmpty {
                checksRow
            }
        }
        .padding(12)
        .background(BurinColors.surfaceChrome)
        .continuousCornerRadius(BurinCornerRadius.md)
    }

    private var stateBadge: some View {
        VStack(spacing: 2) {
            Image(systemName: stateSymbol(receipt.classification.state))
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(stateColor(receipt.classification.state))
            Text(receipt.classification.state)
                .font(.burin(BurinFontSize.caption, weight: .bold))
                .foregroundColor(stateColor(receipt.classification.state))
        }
        .frame(width: 76)
    }

    private var approvalBadge: some View {
        let tone: PersonaPillTone
        switch receipt.approvalState {
        case "needs_human": tone = .warning
        case "autopilot": tone = .success
        case "no_mutation": tone = .neutral
        case "dry_run": tone = .muted
        default: tone = .neutral
        }
        return PersonaPill(text: approvalLabel(receipt.approvalState), tone: tone)
    }

    private var actionRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.right.circle")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            Text("Action: \(formatActionName(receipt.classification.action))")
                .font(.burin(BurinFontSize.caption, weight: .medium))
            Spacer()
            if receipt.evidence.snapshot.inMergeQueue {
                Image(systemName: "tray.full")
                    .font(.system(size: 11))
                    .foregroundColor(BurinColors.accent)
                Text("In merge queue")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.accent)
            }
            if receipt.evidence.snapshot.behindBy > 0 {
                Text("Behind by \(receipt.evidence.snapshot.behindBy)")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.orange)
            }
        }
    }

    private var metadataRow: some View {
        HStack(spacing: 12) {
            metaCell(
                icon: "checkmark.shield",
                text: String(localized: "\(receipt.evidence.snapshot.approvals) approval\(receipt.evidence.snapshot.approvals == 1 ? "" : "s")")
            )
            if !receipt.evidence.snapshot.labels.isEmpty {
                metaCell(
                    icon: "tag",
                    text: receipt.evidence.snapshot.labels.joined(separator: ", ")
                )
            }
            metaCell(
                icon: "arrow.triangle.branch",
                text: String(localized: "review: \(formatReviewDecision(receipt.evidence.snapshot.reviewDecision))")
            )
            metaCell(
                icon: "circle.hexagongrid",
                text: String(localized: "mergeable: \(receipt.evidence.snapshot.mergeableState)")
            )
            Spacer()
            Text(String(receipt.headSha.prefix(8)))
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.secondary)
        }
    }

    private var checksRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.seal")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            ForEach(Array(receipt.checksObserved.enumerated()), id: \.offset) { _, check in
                checkPill(check)
            }
        }
    }

    private func checkPill(_ check: MergeCheck) -> some View {
        let icon: String
        let color: Color
        switch check.conclusion {
        case "success": icon = "checkmark.circle.fill"; color = .green
        case "failure": icon = "xmark.octagon.fill"; color = .red
        case nil where check.status == "in_progress": icon = "hourglass"; color = .orange
        default: icon = "minus.circle"; color = .secondary
        }
        return HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundColor(color)
            Text(check.name)
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.secondary)
        }
    }

    private func metaCell(icon: String, text: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundColor(.secondary)
            Text(text)
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.secondary)
        }
    }

    private func stateSymbol(_ state: String) -> String {
        switch state {
        case "queued": return "tray.full"
        case "behind": return "arrow.up.arrow.down"
        case "draft": return "pencil.circle"
        case "blocked": return "exclamationmark.octagon"
        case "dirty": return "exclamationmark.triangle"
        case "local_repair": return "wrench.and.screwdriver"
        case "merged": return "checkmark.seal.fill"
        case "closed": return "xmark.octagon"
        default: return "circle"
        }
    }

    private func stateColor(_ state: String) -> Color {
        switch state {
        case "queued": return BurinColors.accent
        case "merged": return .green
        case "blocked", "dirty": return .orange
        case "local_repair": return .orange
        case "closed": return .red
        case "draft": return .secondary
        default: return .secondary
        }
    }

    private func approvalLabel(_ raw: String) -> String {
        switch raw {
        case "needs_human": return "Needs human"
        case "autopilot": return "Autopilot"
        case "no_mutation": return "Read-only"
        case "dry_run": return "Dry run"
        default: return raw
        }
    }

    private func formatActionName(_ action: String) -> String {
        action.replacingOccurrences(of: "_", with: " ")
    }

    private func formatReviewDecision(_ raw: String) -> String {
        switch raw {
        case "APPROVED": return "approved"
        case "REVIEW_REQUIRED": return "needed"
        case "CHANGES_REQUESTED": return "changes requested"
        default: return raw.lowercased()
        }
    }
}

struct MergeCaptainApprovalCard: View {
    let request: MergeApprovalRequest

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised.fill")
                    .foregroundColor(.orange)
                Text(request.kind.displayName)
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                Spacer()
                Text("#\(request.receipt.prNumber)")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }
            Text(request.receipt.prTitle)
                .font(.burin(BurinFontSize.body))
            HStack(spacing: 8) {
                Text("State: \(request.receipt.classification.state)")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                Text("Action: \(request.receipt.classification.action.replacingOccurrences(of: "_", with: " "))")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }
            Text(request.receipt.classification.reason)
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.secondary)
                .italic()
        }
        .padding(12)
        .background(BurinColors.warningSubtle)
        .continuousCornerRadius(BurinCornerRadius.md)
    }
}

struct MergeCaptainRepairWorkerCard: View {
    let receipt: MergeReceipt

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "wrench.and.screwdriver.fill")
                    .foregroundColor(BurinColors.accent)
                Text(repairTitle)
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                Spacer()
                if let status = receipt.repairRun?.status {
                    PersonaPill(text: status, tone: tone(for: status))
                }
            }
            HStack(spacing: 6) {
                Text("PR #\(receipt.prNumber): \(receipt.prTitle)")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }
            if let blocking = receipt.repairRun?.blockingActions, !blocking.isEmpty {
                Text("Blocking: \(blocking.joined(separator: ", "))")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.orange)
            }
            if let summary = receipt.repairRun?.outputSummary {
                outputSummaryRow(summary)
            }
            if let validationErrors = receipt.repairRun?.validationErrors, !validationErrors.isEmpty {
                ForEach(Array(validationErrors.enumerated()), id: \.offset) { _, error in
                    Text("⚠︎ \(error)")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.red)
                }
            }
            if let parent = receipt.repairRun?.parentReceiptRef {
                parentLink(parent)
            }
        }
        .padding(12)
        .background(BurinColors.surfaceChrome)
        .continuousCornerRadius(BurinCornerRadius.md)
    }

    private var repairTitle: String {
        let bundle = receipt.repairRun?.bundleKind ?? "repair"
        return "Repair worker, \(bundle)"
    }

    private func outputSummaryRow(_ summary: MergeRepairOutputSummary) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let diagnosis = summary.diagnosis, !diagnosis.isEmpty {
                Text("Diagnosis: \(diagnosis)")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }
            HStack(spacing: 12) {
                if let count = summary.filesChangedCount {
                    Text("Changed files: \(count)")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                }
                if let count = summary.testsRunCount {
                    Text("Tests run: \(count)")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                }
                if let count = summary.commitsCreatedCount {
                    Text("Commits: \(count)")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                }
                if let pushed = summary.pushed {
                    Text(pushed ? "Pushed" : "Local only")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                }
                if let risk = summary.residualRisk, !risk.isEmpty {
                    Text("Residual risk: \(risk)")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.orange)
                }
            }
        }
    }

    private func parentLink(_ ref: MergeRepairParentRef) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "link")
                .font(.system(size: 10))
                .foregroundColor(.secondary)
            if let sweep = ref.sweepId {
                Text("sweep: \(sweep)")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }
            if let prior = ref.priorState {
                Text("prior: \(prior)")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }
        }
    }

    private func tone(for status: String) -> PersonaPillTone {
        switch status {
        case "completed", "applied": return .success
        case "failed", "errored": return .warning
        case "blocked", "needs_human": return .warning
        default: return .neutral
        }
    }
}

struct MergeCaptainReceiptCard: View {
    let receipt: MergeReceipt

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: outcomeSymbol)
                    .foregroundColor(outcomeColor)
                Text(outcomeLabel)
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                Spacer()
                Text("#\(receipt.prNumber)")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }
            Text(receipt.prTitle)
                .font(.burin(BurinFontSize.body))
            HStack(spacing: 8) {
                Text("State: \(receipt.classification.state)")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                Text("Action: \(receipt.classification.action.replacingOccurrences(of: "_", with: " "))")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                Spacer()
                Text(formatObservedAt(receipt.observedAtMs))
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }
            if !receipt.classification.reason.isEmpty {
                Text(receipt.classification.reason)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                    .italic()
            }
        }
        .padding(12)
        .background(BurinColors.surfaceChrome)
        .continuousCornerRadius(BurinCornerRadius.md)
    }

    private var outcomeLabel: String {
        switch receipt.finalOutcome {
        case "merged": return "Merged"
        case "closed": return "Closed"
        case "escalated": return "Escalated"
        default: return receipt.finalOutcome.capitalized
        }
    }

    private var outcomeSymbol: String {
        switch receipt.finalOutcome {
        case "merged": return "checkmark.seal.fill"
        case "closed": return "xmark.octagon.fill"
        case "escalated": return "exclamationmark.bubble.fill"
        default: return "doc.text"
        }
    }

    private var outcomeColor: Color {
        switch receipt.finalOutcome {
        case "merged": return .green
        case "closed": return .red
        case "escalated": return .orange
        default: return .secondary
        }
    }

    private func formatObservedAt(_ millis: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(millis) / 1000.0)
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .medium
        return formatter.string(from: date)
    }
}
