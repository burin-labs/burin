//
//  ChannelEventView.swift
//  BurinApp
//
//  IDE rendering for the channel emit / match audit envelopes carried
//  through `TranscriptEntry.channelEmit` / `TranscriptEntry.channelMatch`
//  (B-08 of epic #940). Cards mirror the contract: a compact one-liner with the scope chip,
//  resolved name, and an expandable payload preview. Operator-only
//  affordances (cancel subscription, replay) live in the dedicated
//  `/channels` view and are intentionally absent from the inline card.
//

import BurinCore
import SwiftUI

struct ChannelEmitCardView: View {
    let entry: ChannelEmitEntry

    var body: some View {
        ChannelEventCardChrome(
            accent: .emit,
            iconSymbol: "arrow.up.forward.circle.fill",
            statusLabel: "EMIT",
            headline: EventPresenter.channelEmitHeadline(entry),
            ageDate: entry.createdAt,
            details: details,
            payloadPreview: EventPresenter.channelEmitPayloadPreview(entry)
        )
        .accessibilityLabel(accessibilityLabel)
    }

    private var details: [String] {
        var items: [String] = []
        if !entry.topic.isEmpty, entry.topic != entry.nameResolved {
            items.append("topic \(entry.topic)")
        }
        if let pipeline = nonEmpty(entry.pipelineId) {
            items.append("pipeline \(pipeline)")
        }
        if !entry.inserted {
            items.append("duplicate")
        }
        return items
    }

    private var accessibilityLabel: String {
        var parts = ["channel emit", EventPresenter.channelEmitHeadline(entry)]
        if let payload = EventPresenter.channelEmitPayloadPreview(entry) {
            parts.append(payload)
        }
        return parts.joined(separator: ", ")
    }

    private func nonEmpty(_ value: String?) -> String? {
        value.trimmedNonEmpty
    }
}

struct ChannelMatchCardView: View {
    let entry: ChannelMatchEntry

    var body: some View {
        ChannelEventCardChrome(
            accent: .match,
            iconSymbol: "arrow.down.forward.circle.fill",
            statusLabel: "MATCH",
            headline: EventPresenter.channelMatchHeadline(entry),
            ageDate: entry.createdAt,
            details: details,
            payloadPreview: nil
        )
        .accessibilityLabel(accessibilityLabel)
    }

    private var details: [String] {
        var items: [String] = []
        if let batch = EventPresenter.channelMatchBatchLabel(entry) {
            items.append(batch)
        }
        items.append("\(entry.handlerKind) → \(entry.handlerResultKind)")
        if let detail = nonEmpty(entry.handlerResultDetail) {
            items.append(detail)
        }
        if let session = nonEmpty(entry.matchedInSessionId) {
            items.append("session \(session.prefix(8))")
        }
        return items
    }

    private var accessibilityLabel: String {
        var parts = ["channel match", EventPresenter.channelMatchHeadline(entry)]
        if let batch = EventPresenter.channelMatchBatchLabel(entry) {
            parts.append(batch)
        }
        return parts.joined(separator: ", ")
    }

    private func nonEmpty(_ value: String?) -> String? {
        value.trimmedNonEmpty
    }
}

// MARK: - Shared chrome

private struct ChannelEventCardChrome: View {
    let accent: EventPresenter.ChannelAccent
    let iconSymbol: String
    let statusLabel: String
    let headline: String
    let ageDate: Date
    let details: [String]
    let payloadPreview: String?

    @State private var isPayloadExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            if let payloadPreview {
                payloadRow(payloadPreview)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(accentColor.opacity(0.045))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(accentColor.opacity(0.18), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .contain)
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
                    Text(headline)
                        .font(AgentTypography.font(12, weight: .semibold, minimum: 11))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(ageText)
                        .font(AgentTypography.font(10, minimum: 9))
                        .foregroundColor(.secondary)
                }
                if !details.isEmpty {
                    Text(details.metadataJoined())
                        .font(AgentTypography.font(10, minimum: 9))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .help(details.metadataJoined())
                }
            }
        }
    }

    @ViewBuilder
    private func payloadRow(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(action: { isPayloadExpanded.toggle() }, label: {
                HStack(spacing: 4) {
                    Image(systemName: isPayloadExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                    Text(isPayloadExpanded ? "Hide payload" : "Inspect payload")
                        .font(AgentTypography.font(10, weight: .medium, minimum: 9))
                }
                .foregroundColor(accentColor)
            })
            .buttonStyle(.plain)
            .accessibilityLabel(isPayloadExpanded ? "Hide payload" : "Inspect payload")

            if isPayloadExpanded {
                Text(text)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.primary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .textBackgroundColor).opacity(0.75))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(Color.secondary.opacity(0.16), lineWidth: 1)
                    )
                    .textSelection(.enabled)
            }
        }
        .padding(.leading, 28)
    }

    private var statusPill: some View {
        Text(statusLabel)
            .font(AgentTypography.font(9, weight: .bold, minimum: 8))
            .foregroundColor(accentColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(accentColor.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    private var accentColor: Color {
        switch accent {
        case .emit: return BurinColors.info
        case .match: return .teal
        }
    }

    private var ageText: String {
        let seconds = max(0, Int(Date().timeIntervalSince(ageDate)))
        if seconds < 60 { return "\(seconds)s ago" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        return "\(hours / 24)d ago"
    }
}
