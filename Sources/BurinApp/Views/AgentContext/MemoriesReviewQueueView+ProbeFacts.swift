//
//  MemoriesReviewQueueView+ProbeFacts.swift
//  burin
//

import Foundation
import SwiftUI

extension MemoriesReviewQueueView {
    func probeFactRow(_ fact: HarnProbeFact) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.seal")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.accent)
                Text(fact.probeKind?.capitalized ?? "Probe")
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .foregroundColor(.secondary)
                if let confidence = fact.confidence {
                    metadataPill("confidence \(String(format: "%.2f", confidence))", tint: .secondary)
                }
                Spacer()
                Text(probeStoredLabel(fact.storedAt))
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            }
            Text(fact.claim)
                .font(.burin(BurinFontSize.body))
                .lineLimit(3)
                .textSelection(.enabled)
            if let snippet = fact.evidence.compactMap(\.snippet).first {
                Text(snippet)
                    .font(.burin(BurinFontSize.label, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
        }
        .padding(.vertical, 4)
    }

    private func probeStoredLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}
