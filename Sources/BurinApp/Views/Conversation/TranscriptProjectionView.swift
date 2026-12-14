//
//  TranscriptProjectionView.swift
//  BurinApp
//
//  Audit row for Harn transcript projection decisions.
//

import SwiftUI

import BurinCore

struct TranscriptProjectionCardView: View {
    let entry: TranscriptProjectionEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: projectionSymbolName)
                    .font(AgentTypography.font(12, minimum: 11))
                    .foregroundColor(entry.providerSafetyBlocked ? .orange : BurinColors.accent)
                Text("Model history projected")
                    .font(AgentTypography.font(12, weight: .semibold, minimum: 11))
                    .foregroundColor(.primary)
                Spacer()
                Text(entry.policy)
                    .font(AgentTypography.font(10, weight: .medium, minimum: 9))
                    .foregroundColor(BurinColors.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(BurinColors.accent.opacity(0.1))
                    .continuousCornerRadius(4)
            }

            Text(entry.reason)
                .font(AgentTypography.font(11, minimum: 10))
                .foregroundColor(.secondary)
                .lineLimit(2)

            HStack(spacing: 10) {
                projectionFact(String(localized: "kept"), String(entry.keptCount))
                projectionFact(String(localized: "dropped"), String(entry.droppedCount))
                projectionFact(String(localized: "hash"), entry.shortPrefixHash)
                if entry.providerSafetyBlocked {
                    projectionFact(String(localized: "provider safety"), "blocked")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.secondary.opacity(0.05))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.secondary.opacity(0.12), lineWidth: 1)
        )
        .continuousCornerRadius(8)
        .accessibilityElement(children: .combine)
    }

    private var projectionSymbolName: String {
        entry.providerSafetyBlocked ? "exclamationmark.shield.fill" : "arrow.triangle.2.circlepath"
    }

    private func projectionFact(_ label: String, _ value: String) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(AgentTypography.font(9, minimum: 8))
                .foregroundColor(.secondary)
            Text(value)
                .font(
                    AgentTypography.font(9, weight: .medium, minimum: 8)
                        .monospacedDigit()
                )
                .foregroundColor(.primary.opacity(0.78))
        }
    }
}
