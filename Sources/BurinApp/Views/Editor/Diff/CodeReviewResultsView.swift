//
//  CodeReviewResultsView.swift
//  burin
//
//  Displays structured code review suggestions grouped by file.
//

import SwiftUI

struct CodeReviewResultsView: View {
    @Binding var result: CodeReviewResult?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let result = result {
            VStack(spacing: 0) {
                headerBar(result)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        summaryCard(result.summary)
                        if result.groupedByFile.isEmpty {
                            // Without a suggestion there was nothing to dismiss.
                            if !result.suggestions.isEmpty { allDismissedView }
                        } else {
                            ForEach(result.groupedByFile, id: \.filePath) { group in
                                fileSection(group.filePath, suggestions: group.suggestions)
                            }
                        }
                    }
                    .padding(16)
                }
                Divider()
                bottomBar(result)
            }
            .frame(minWidth: 600, idealWidth: 800, minHeight: 400, idealHeight: 600)
        }
    }

    // MARK: - Header

    @ViewBuilder
    private func headerBar(_ result: CodeReviewResult) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "eye.circle.fill")
                .font(.burin(BurinFontSize.title))
                .foregroundStyle(reviewAccent)

            Text("Branch review: ")
                .font(.burin(BurinFontSize.subheadline, weight: .medium))
            + Text(result.branch)
                .font(.burin(BurinFontSize.subheadline, weight: .semibold))
            + Text(" vs ")
                .font(.burin(BurinFontSize.subheadline, weight: .medium))
                .foregroundStyle(.secondary)
            + Text(result.baseBranch)
                .font(.burin(BurinFontSize.subheadline, weight: .semibold))

            Spacer()

            severityBadges(result)

            Button("Done") { dismiss() }
                .buttonStyle(.burinPrimary)
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    @ViewBuilder
    private func severityBadges(_ result: CodeReviewResult) -> some View {
        HStack(spacing: 6) {
            if result.criticalCount > 0 {
                badge(String(localized: "\(result.criticalCount) critical"), color: .red)
            }
            if result.suggestionCount > 0 {
                badge(String(localized: "\(result.suggestionCount) suggestion\(result.suggestionCount == 1 ? "" : "s")"), color: BurinColors.info)
            }
            if result.nitpickCount > 0 {
                badge(String(localized: "\(result.nitpickCount) nitpick\(result.nitpickCount == 1 ? "" : "s")"), color: .gray)
            }
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.label, weight: .medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15))
            .foregroundStyle(color)
            .continuousCornerRadius(BurinCornerRadius.sm)
    }

    // MARK: - Summary

    private func summaryCard(_ summary: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Summary")
                .font(.burin(BurinFontSize.body, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            Text(summary)
                .font(.burin(BurinFontSize.subheadline))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.03))
        .continuousCornerRadius(BurinCornerRadius.lg)
    }

    // MARK: - File sections

    @ViewBuilder
    private func fileSection(_ filePath: String, suggestions: [ReviewSuggestion]) -> some View {
        let activeSuggestions = suggestions.filter { !$0.isDismissed }
        VStack(alignment: .leading, spacing: 0) {
            // File header
            HStack(spacing: 6) {
                Image(systemName: "doc.text")
                    .font(.burin(BurinFontSize.body))
                    .foregroundStyle(.secondary)
                Text(filePath)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    .foregroundStyle(.primary)
                Spacer()
                Text("Suggestions: \(activeSuggestions.count)")
                    .font(.burin(BurinFontSize.label))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.05))

            // Suggestions
            ForEach(Array(activeSuggestions.enumerated()), id: \.element.id) { index, suggestion in
                suggestionRow(suggestion)
                if index < activeSuggestions.count - 1 {
                    Divider().padding(.leading, 12)
                }
            }
        }
        .continuousCornerRadius(BurinCornerRadius.lg)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.primary.opacity(0.1), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func suggestionRow(_ suggestion: ReviewSuggestion) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                severityIcon(suggestion.severity)

                VStack(alignment: .leading, spacing: 2) {
                    Text(suggestion.title)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))

                    if let range = suggestion.lineRange, range.count >= 2 {
                        Text("Lines \(range[0])–\(range[1])")
                            .font(.burin(BurinFontSize.label))
                            .foregroundStyle(.secondary)
                    } else if let range = suggestion.lineRange, range.count == 1 {
                        Text("Line \(range[0])")
                            .font(.burin(BurinFontSize.label))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Button(action: {
                    dismissSuggestion(suggestion.id)
                                }, label: {
                    Image(systemName: "xmark.circle")
                        .font(.burin(BurinFontSize.bodyLarge))
                        .foregroundStyle(.secondary)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .help("Dismiss")
                .accessibilityLabel("Dismiss")
            }

            Text(suggestion.description)
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            if let code = suggestion.suggestedChange {
                Text(code)
                    .font(.burin(BurinFontSize.body, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.04))
                    .continuousCornerRadius(BurinCornerRadius.md)
            }
        }
        .padding(12)
    }

    @ViewBuilder
    private func severityIcon(_ severity: ReviewSeverity) -> some View {
        switch severity {
        case .critical:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundStyle(.red)
                .accessibilityLabel("Critical")
        case .suggestion:
            Image(systemName: "lightbulb.fill")
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundStyle(BurinColors.info)
                .accessibilityLabel("Suggestion")
        case .nitpick:
            Image(systemName: "text.magnifyingglass")
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundStyle(.gray)
                .accessibilityLabel("Nitpick")
        }
    }

    // MARK: - Empty state

    private var allDismissedView: some View {
        VStack(spacing: 8) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 24))
                .foregroundStyle(.green)
            Text("All suggestions dismissed")
                .font(.burin(BurinFontSize.subheadline))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
    }

    // MARK: - Bottom bar

    private func bottomBar(_ result: CodeReviewResult) -> some View {
        HStack {
            Text("Suggestions: \(result.suggestions.count)")
                .font(.burin(BurinFontSize.body))
                .foregroundStyle(.secondary)

            if result.dismissedCount > 0 {
                Text("\(result.dismissedCount) dismissed")
                    .font(.burin(BurinFontSize.body))
                    .foregroundStyle(.tertiary)
            }

            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: - Actions

    private func dismissSuggestion(_ id: UUID) {
        guard var r = result,
              let idx = r.suggestions.firstIndex(where: { $0.id == id }) else { return }
        withAnimation(.easeOut(duration: 0.2)) {
            r.suggestions[idx].isDismissed = true
            result = r
        }
    }
}
