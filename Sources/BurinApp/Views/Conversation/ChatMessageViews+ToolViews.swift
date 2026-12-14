//
//  ChatMessageViews+ToolViews.swift
//  burin
//
// Tool call and tool result rendering in chat messages
//

import SwiftUI

// MARK: - Welcome View

struct WelcomeView: View {
    var accentColor: Color = BurinColors.accent
    let onSelectSuggestion: (String, ChatMode) -> Void

    private struct Suggestion: Identifiable {
        let id: String
        let icon: String
        let title: String
        let prompt: String
        let mode: ChatMode
    }

    private var suggestions: [Suggestion] {
        [
            Suggestion(id: "understand", icon: "doc.text.magnifyingglass", title: String(localized: "Understand this project"), prompt: "Explain how this project fits together.", mode: .ask),
            Suggestion(id: "design", icon: "ruler", title: String(localized: "Design a component"), prompt: "Help me design a new component for this project.", mode: .architect),
            Suggestion(id: "explore", icon: "lightbulb", title: String(localized: "Think through an idea"), prompt: "Help me think through an architecture or product idea. Challenge assumptions and weigh the tradeoffs before recommending a design.", mode: .plan),
            Suggestion(id: "build", icon: "hammer", title: String(localized: "Build and verify a feature"), prompt: "Build and verify a feature in this project.", mode: .agent)
        ]
    }

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "brain.head.profile")
                .font(AgentTypography.font(30, minimum: 28))
                .foregroundColor(accentColor.opacity(0.75))

            Text("What would you like to work on?")
                .font(.burin(BurinFontSize.headline, weight: .semibold))
                .foregroundColor(.gray)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(suggestions) { suggestion in
                    Button(action: { onSelectSuggestion(suggestion.prompt, suggestion.mode) }, label: {
                        HStack(spacing: 8) {
                            // SF Symbols differ in width; a fixed column lines up the titles.
                            Image(systemName: suggestion.icon)
                                .frame(width: 18)
                            Text(suggestion.title)
                        }
                        .font(AgentTypography.font(12, minimum: 11))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    })
                    .buttonStyle(.plain)
                    .plainButtonHover()
                    .accessibilityLabel(suggestion.title)
                    .accessibilityHint(String(localized: "Choose \(suggestion.mode.displayName) and add prompt to message"))
                    .accessibilityIdentifier("welcome-suggestion-\(suggestion.id)")
                }
            }
            .frame(maxWidth: 230)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.vertical, 20)
    }
}

// MARK: - Message Cost Badge

struct MessageCostBadge: View {
    let usage: ChatEntry.MessageTokenUsage
    let showUSD: Bool
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                Image(systemName: "speedometer")
                    .font(AgentTypography.font(9, minimum: 8))
                Text(summaryText)
                    .font(AgentTypography.font(10, minimum: 9))
            }
            .foregroundColor(.gray.opacity(0.5))
            .contentShape(Rectangle())
            .onTapGesture { isExpanded.toggle() }

            if isExpanded {
                VStack(alignment: .leading, spacing: 1) {
                    badgeRow(String(localized: "Input"), value: formatCount(usage.inputTokens))
                    badgeRow(String(localized: "Output"), value: formatCount(usage.outputTokens))
                    if usage.cacheReadTokens > 0 {
                        badgeRow(String(localized: "Cache read"), value: formatCount(usage.cacheReadTokens))
                    }
                    if usage.cacheWriteTokens > 0 {
                        badgeRow(String(localized: "Cache write"), value: formatCount(usage.cacheWriteTokens))
                    }
                    if let model = usage.modelId {
                        badgeRow(String(localized: "Model"), value: model)
                    }
                    badgeRow(String(localized: "Cost"), value: String(format: "$%.4f", usage.costUSD))
                }
                .padding(4)
                .background(BurinColors.surfaceChrome)
                .continuousCornerRadius(BurinCornerRadius.sm)
            }
        }
    }

    private var summaryText: String {
        CostTracker.shared.formatCostOrTokens(cost: usage.costUSD, tokens: usage.totalTokens)
    }

    private func badgeRow(_ label: String, value: String) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .frame(width: 70, alignment: .trailing)
            Text(value)
        }
        .font(AgentTypography.font(9, minimum: 8))
        .foregroundColor(.gray.opacity(0.6))
    }

    private func formatCount(_ count: Int) -> String {
        if count >= 1000 { return String(format: "%.1fK", Double(count) / 1000.0) }
        return "\(count)"
    }
}

// MARK: - Sub-Agent Activity View

struct SubAgentActivityView: View {
    let entry: ChatEntry
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "gearshape.2")
                    .font(AgentTypography.font(11, minimum: 10))
                    .foregroundColor(.orange.opacity(0.7))
                Text(entry.toolName ?? "Sub-agent")
                    .font(AgentTypography.font(12, weight: .medium, minimum: 11))
                    .foregroundColor(.orange.opacity(0.8))
                if let input = entry.toolInput {
                    Text(input)
                        .font(AgentTypography.font(11, minimum: 10))
                        .foregroundColor(.gray.opacity(0.6))
                        .lineLimit(1)
                }
                Spacer()
                if entry.isToolError {
                    Text("failed")
                        .font(AgentTypography.font(10, weight: .medium, minimum: 9))
                        .foregroundColor(.red.opacity(0.7))
                } else if let result = entry.toolResult, !result.isEmpty {
                    Text("fixed")
                        .font(AgentTypography.font(10, weight: .medium, minimum: 9))
                        .foregroundColor(.green.opacity(0.7))
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { isExpanded.toggle() }

            if isExpanded, let result = entry.toolResult, !result.isEmpty {
                Text(result)
                    .font(AgentTypography.font(11, minimum: 10))
                    .foregroundColor(.gray.opacity(0.7))
                    .padding(.leading, 16)
                    .padding(.top, 2)
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(Color.orange.opacity(0.04))
        .continuousCornerRadius(BurinCornerRadius.md)
    }
}

// MARK: - Exploration Result View

struct ExplorationResultView: View {
    let entry: ChatEntry
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(AgentTypography.font(11, minimum: 10))
                    .foregroundColor(.cyan.opacity(0.7))
                Text(entry.toolInput ?? "Explore")
                    .font(AgentTypography.font(12, weight: .medium, minimum: 11))
                    .foregroundColor(.cyan.opacity(0.8))
                    .lineLimit(1)
                Spacer()
                if let result = entry.toolResult {
                    Text(result)
                        .font(AgentTypography.font(10, minimum: 9))
                        .foregroundColor(.gray.opacity(0.5))
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { isExpanded.toggle() }

            if isExpanded, !entry.text.isEmpty {
                Text(entry.text)
                    .font(AgentTypography.font(11, minimum: 10))
                    .foregroundColor(.gray.opacity(0.7))
                    .padding(.leading, 16)
                    .padding(.top, 2)
                    .textSelection(.enabled)
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(Color.cyan.opacity(0.04))
        .continuousCornerRadius(BurinCornerRadius.md)
    }
}
