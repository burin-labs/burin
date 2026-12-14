//
//  ProbeResultInlineView.swift
//  burin
//

import SwiftUI

struct EditorProbeInlineState: Equatable {
    enum Phase: Equatable {
        case running
        case completed(HarnProbeResult)
        case failed(String)
    }

    let line: Int
    let selectedPreview: String
    var phase: Phase
}

struct ProbeResultInlineView: View {
    let state: EditorProbeInlineState
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            statusIcon
                .font(.burin(BurinFontSize.body, weight: .semibold))
                .foregroundColor(tint)
                .frame(width: 16, height: 16)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.burin(BurinFontSize.label, weight: .semibold))
                        .foregroundColor(.primary)
                    Text(state.selectedPreview)
                        .font(.burin(BurinFontSize.label, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.burin(BurinFontSize.caption, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .plainButtonHover()
                    .accessibilityLabel("Dismiss probe result")
                }
                Text(detail)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
                if let metadata {
                    Text(metadata)
                        .font(.burin(BurinFontSize.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .textSelection(.enabled)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: 420, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.96))
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.sm)
                .stroke(tint.opacity(0.45), lineWidth: 1)
        )
        .continuousCornerRadius(BurinCornerRadius.sm)
        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        .padding(.leading, 56)
        .padding(.top, 2)
        .transition(.opacity)
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch state.phase {
        case .running:
            ProgressView()
                .controlSize(.small)
        case .completed(let result):
            Image(systemName: result.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
        }
    }

    private var title: String {
        switch state.phase {
        case .running:
            return String(localized: "Probe typecheck running")
        case .completed(let result):
            return result.passed ? String(localized: "Probe typecheck passed") : String(localized: "Probe typecheck failed")
        case .failed:
            return String(localized: "Probe typecheck failed")
        }
    }

    private var detail: String {
        switch state.phase {
        case .running:
            return "Checking selection with Harn."
        case .completed(let result):
            return result.observed
        case .failed(let message):
            return message
        }
    }

    private var metadata: String? {
        switch state.phase {
        case .running, .failed:
            return nil
        case .completed(let result):
            let parts = [
                result.evidence?.traceID.map { "trace \($0)" },
                result.factID.map { "fact \($0)" }
            ].compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: " - ")
        }
    }

    private var tint: Color {
        switch state.phase {
        case .running:
            return BurinColors.accent
        case .completed(let result):
            return result.passed ? .green : .red
        case .failed:
            return .orange
        }
    }
}
