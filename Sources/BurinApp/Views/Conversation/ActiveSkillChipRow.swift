//
//  ActiveSkillChipRow.swift
//  burin
//
//  Tool Use chip row — an inline surface above the chat input that
//  renders Harn's live skill / tool-search state. Subscribes to
//  `ConversationRuntimeState.activeSkills` and
//  `ConversationRuntimeState.lastToolSearch`, which are populated by
//  `IDEAgentDelegate` from ACP `skill_*` / `tool_search_*` session
//  updates — no polling.
//

import BurinCore
import SwiftUI

struct ActiveSkillChipRow: View {
    @ObservedObject var runtime: ConversationRuntimeState
    /// Catalog state (shown, omitted, eligible) and tool-search promotions
    /// describe what the model was offered, not what changed its behavior.
    /// They are agent-facing, so only Debug mode shows them.
    @AppStorage(ConversationManager.debugModeDefaultsKey) private var debugMode = false

    /// One size for every word in a chip, so state and name read as one label.
    static var chipFont: Font { AgentTypography.font(10, minimum: 9) }
    static var chipNameFont: Font { AgentTypography.font(10, weight: .medium, minimum: 9) }

    var body: some View {
        let states = visibleSkillStates
        let search = debugMode ? runtime.lastToolSearch : nil
        if states.isEmpty && runtime.activeSkills.isEmpty && search == nil {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: 3) {
                if !states.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(states) { skill in
                                SkillStateChip(skill: skill)
                            }
                        }
                        .padding(.horizontal, 10)
                    }
                } else if !runtime.activeSkills.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(runtime.activeSkills) { skill in
                                SkillChip(skill: skill)
                            }
                        }
                        .padding(.horizontal, 10)
                    }
                }
                if let search {
                    ToolSearchLine(search: search)
                        .padding(.horizontal, 10)
                }
            }
            .padding(.vertical, 3)
        }
    }

    /// Loaded skills shape the agent's behavior, so they stay visible. The
    /// rest of the catalog state is diagnostic.
    private var visibleSkillStates: [SkillStateSnapshot] {
        debugMode ? runtime.skillStates : runtime.skillStates.filter { $0.state == .loaded }
    }
}

private struct SkillStateChip: View {
    let skill: SkillStateSnapshot
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: iconName)
                .font(ActiveSkillChipRow.chipFont)
                .foregroundColor(color.opacity(0.85))
            Text(label)
                .font(ActiveSkillChipRow.chipFont)
                .foregroundColor(color.opacity(0.9))
            Text(skill.name)
                .font(ActiveSkillChipRow.chipNameFont)
                .foregroundColor(.primary.opacity(0.85))
            if !skill.allowedTools.isEmpty {
                Text("Tools: \(skill.allowedTools.count)")
                    .font(ActiveSkillChipRow.chipFont)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(color.opacity(isHovering ? 0.13 : 0.08))
        .continuousCornerRadius(BurinCornerRadius.sm)
        .onHover { isHovering = $0 }
        .help(helpText)
    }

    private var label: String {
        switch skill.state {
        case .loaded:
            String(localized: "Loaded")
        case .shown:
            String(localized: "Shown")
        case .omitted:
            String(localized: "Omitted")
        case .eligible:
            String(localized: "Eligible")
        }
    }

    private var iconName: String {
        switch skill.state {
        case .loaded:
            "sparkles"
        case .shown:
            "eye"
        case .omitted:
            "eye.slash"
        case .eligible:
            "circle"
        }
    }

    private var color: Color {
        switch skill.state {
        case .loaded:
            .green
        case .shown:
            BurinColors.reasoning
        case .omitted:
            .orange
        case .eligible:
            .secondary
        }
    }

    private var helpText: String {
        var parts: [String] = ["Skill: \(skill.name)", "State: \(label)"]
        if let reason = skill.reason, !reason.isEmpty {
            parts.append("Reason: \(reason)")
        }
        if let reason = skill.omissionReason, !reason.isEmpty {
            parts.append("Omission: \(reason)")
        }
        if !skill.allowedTools.isEmpty {
            parts.append("Scoped tools: \(skill.allowedTools.joined(separator: ", "))")
        }
        if let iteration = skill.iteration {
            parts.append("Iteration: \(iteration)")
        }
        return parts.joined(separator: "\n")
    }
}

private struct SkillChip: View {
    let skill: ActiveSkill
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "sparkles")
                .font(ActiveSkillChipRow.chipFont)
                .foregroundColor(BurinColors.reasoning.opacity(0.8))
            Text(skill.name)
                .font(ActiveSkillChipRow.chipNameFont)
                .foregroundColor(.primary.opacity(0.85))
            if !skill.allowedTools.isEmpty {
                Text("Tools: \(skill.allowedTools.count)")
                    .font(ActiveSkillChipRow.chipFont)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(BurinColors.reasoning.opacity(isHovering ? 0.12 : 0.07))
        .continuousCornerRadius(BurinCornerRadius.sm)
        .onHover { isHovering = $0 }
        .help(helpText)
    }

    private var helpText: String {
        var parts: [String] = ["Skill: \(skill.name)"]
        if let reason = skill.reason, !reason.isEmpty {
            parts.append("Reason: \(reason)")
        }
        if !skill.allowedTools.isEmpty {
            parts.append("Scoped tools: \(skill.allowedTools.joined(separator: ", "))")
        }
        return parts.joined(separator: "\n")
    }
}

private struct ToolSearchLine: View {
    let search: ToolSearchSnapshot

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass")
                .font(ActiveSkillChipRow.chipFont)
                .foregroundColor(BurinColors.info.opacity(0.7))
            if search.promoted.isEmpty {
                Text("Searching tools: \"\(search.query)\"")
                    .font(ActiveSkillChipRow.chipFont)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            } else {
                Text("Promoted: \(search.promoted.joined(separator: ", "))")
                    .font(ActiveSkillChipRow.chipFont)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            if let mode = search.mode, !mode.isEmpty {
                Text("(\(mode))")
                    .font(ActiveSkillChipRow.chipFont)
                    .foregroundColor(.gray.opacity(0.6))
            }
        }
    }
}
