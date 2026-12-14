//
//  DrainDecisionView.swift
//  BurinApp
//
import BurinCore
import Foundation
import SwiftUI

struct DrainDecisionCardView: View {
    let entry: DrainDecisionEntry
    var fixedNow: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            footer
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(accentColor.opacity(0.05))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(accentColor.opacity(0.22), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: iconSymbol)
                .font(AgentTypography.font(13, weight: .semibold, minimum: 12))
                .foregroundColor(accentColor)
                .frame(width: 18, height: 18)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    statusPill
                    Text(EventPresenter.drainDecisionHeadline(entry))
                        .font(AgentTypography.font(12, weight: .semibold, minimum: 11))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(ageText)
                        .font(AgentTypography.font(10, minimum: 9))
                        .foregroundColor(.secondary)
                }
                if let detail = EventPresenter.drainDecisionDetail(entry) {
                    Text(detail)
                        .font(AgentTypography.font(11, minimum: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                        .help(detail)
                }
                Text(deciderText)
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .help(deciderText)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text(footerText)
                .font(AgentTypography.font(10, minimum: 9))
                .foregroundColor(.secondary)
                .lineLimit(1)

            Spacer(minLength: 8)

            Button(action: postOpenTranscriptIntent) {
                Label("Open", systemImage: "doc.text.magnifyingglass")
            }
            .buttonStyle(.burinStandard)
            .controlSize(.small)
            .foregroundColor(accentColor)
            .help("Open settlement-agent transcript")
            .accessibilityLabel("Open settlement-agent transcript")

            if entry.action.isOverridable {
                Button(action: postOverrideIntent) {
                    Label("Override", systemImage: "arrow.uturn.backward")
                }
                .buttonStyle(.burinStandard)
                .controlSize(.small)
                .foregroundColor(.orange.opacity(0.95))
                .help("Override drain decision")
                .accessibilityLabel("Override drain decision")
            }

            if entry.action.isUndoable {
                Button(action: postUndoIntent) {
                    Label("Undo", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(.burinStandard)
                .controlSize(.small)
                .foregroundColor(.red.opacity(0.9))
                .help("Undo settled drain decision")
                .accessibilityLabel("Undo settled drain decision")
            }
        }
        .padding(.leading, 28)
    }

    private var statusPill: some View {
        Text(actionLabel)
            .font(AgentTypography.font(9, weight: .bold, minimum: 8))
            .foregroundColor(accentColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(accentColor.opacity(0.13))
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    private var actionLabel: String {
        entry.action.rawValue.uppercased()
    }

    private var iconSymbol: String {
        switch entry.action {
        case .resume: return "play.circle.fill"
        case .cancel: return "xmark.circle.fill"
        case .handoff: return "person.2.circle.fill"
        case .acknowledge: return "checkmark.circle.fill"
        case .deferItem: return "clock.fill"
        case .wait: return "hourglass"
        case .drain: return "arrow.triangle.2.circlepath.circle.fill"
        case .finalize: return "flag.checkered"
        }
    }

    private var accentColor: Color {
        switch EventPresenter.drainAccent(for: entry.action) {
        case .resume, .finalize: return .green
        case .cancel: return .red
        case .handoff: return BurinColors.reasoning
        case .acknowledge: return BurinColors.info
        case .deferred: return .orange
        case .wait, .drain: return .secondary
        }
    }

    private var shortPipelineId: String {
        String(entry.pipelineId.prefix(8))
    }

    private var accessibilityLabel: String {
        [
            actionLabel,
            EventPresenter.drainDecisionHeadline(entry),
            EventPresenter.drainDecisionDetail(entry),
            deciderText,
            auditText
        ]
            .compactMap { $0 }
            .joined(separator: ", ")
    }

    private var ageText: String {
        let seconds = max(0, Int((fixedNow ?? Date()).timeIntervalSince(entry.createdAt)))
        if seconds < 60 { return "\(seconds)s ago" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        return "\(hours / 24)d ago"
    }

    private var deciderText: String {
        "decider \(entry.settlementAgentSessionId), item \(entry.itemId)"
    }

    private var auditText: String {
        if let signatureVerified = entry.signatureVerified {
            let status = signatureVerified ? "signature verified" : "signature failed"
            return entry.keyId.map { "\(status), key \($0)" } ?? status
        }
        if entry.signature != nil {
            return entry.keyId.map { "signed, key \($0)" } ?? "signed"
        }
        return "unsigned"
    }

    private var footerText: String {
        let signed = entry.signedAtISO.map { ", signed \($0)" } ?? ""
        return "turn \(entry.decidedAtTurn), drain \(shortPipelineId), \(auditText)\(signed)"
    }

    private func postOpenTranscriptIntent() {
        let intent = SubagentTranscriptOpenIntent(
            handle: entry.itemId,
            sessionId: entry.settlementAgentSessionId,
            snapshotRef: nil
        )
        NotificationCenter.default.post(
            name: .openSubagentTranscript,
            object: nil,
            userInfo: intent.asUserInfo
        )
    }

    private func postOverrideIntent() {
        NotificationCenter.default.post(
            name: .drainDecisionControlIntent,
            object: nil,
            userInfo: DrainDecisionControlIntent(
                kind: .override,
                pipelineId: entry.pipelineId,
                itemId: entry.itemId,
                itemSummary: entry.itemSummary,
                originalAction: entry.action.rawValue,
                requestedAction: "cancel"
            ).asUserInfo
        )
    }

    private func postUndoIntent() {
        NotificationCenter.default.post(
            name: .drainDecisionControlIntent,
            object: nil,
            userInfo: DrainDecisionControlIntent(
                kind: .undo,
                pipelineId: entry.pipelineId,
                itemId: entry.itemId,
                itemSummary: entry.itemSummary,
                originalAction: entry.action.rawValue,
                requestedAction: nil
            ).asUserInfo
        )
    }
}
