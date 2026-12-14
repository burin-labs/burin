//
//  TranscriptCompactionView.swift
//  BurinApp
//
//  Audit row for Harn transcript compaction decisions.
//

import SwiftUI

import BurinCore

struct TranscriptCompactionCardView: View {
    let entry: TranscriptCompactionEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .font(AgentTypography.font(12, minimum: 11))
                    .foregroundColor(BurinColors.accent)
                Text("Transcript compacted")
                    .font(AgentTypography.font(12, weight: .semibold, minimum: 11))
                    .foregroundColor(.primary)
                Spacer()
                Text(entry.instructionMode)
                    .font(AgentTypography.font(10, weight: .medium, minimum: 9))
                    .foregroundColor(BurinColors.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(BurinColors.accent.opacity(0.1))
                    .continuousCornerRadius(4)
            }

            HStack(spacing: 10) {
                fact(String(localized: "strategy"), entry.strategy)
                if let applied = entry.divergentAppliedStrategy {
                    fact(String(localized: "applied"), applied)
                }
                fact(String(localized: "mode"), entry.mode)
                fact(String(localized: "archived"), String(entry.archivedMessages))
                fact(String(localized: "tokens"), "\(entry.estimatedTokensBefore)->\(entry.estimatedTokensAfter)")
            }

            if let instructionSource = entry.instructionSource {
                Text("instructions from \(instructionSource)")
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.secondary)
            }

            if let instructions = entry.instructions {
                Text(instructions)
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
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

    private func fact(_ label: String, _ value: String) -> some View {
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
