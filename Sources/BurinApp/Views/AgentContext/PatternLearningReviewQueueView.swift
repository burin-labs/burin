//
//  PatternLearningReviewQueueView.swift
//  burin
//
//  Review UI for Harn-owned repeated-work proposals.
//

import SwiftUI
import BurinCore

struct PatternLearningReviewQueueView: View {
    let projectRoot: String
    @Binding var statusMessage: String?

    @State private var proposals: [PatternLearningProposal] = []
    @State private var selectedProposalID: String?
    @State private var enabled = true
    @State private var isLoading = false

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                filterBar
                Divider()
                List(selection: $selectedProposalID) {
                    ForEach(proposals) { proposal in
                        proposalRow(proposal)
                            .tag(proposal.id as String?)
                    }
                }
            }
            .frame(minWidth: 340, idealWidth: 380)

            detailPane
        }
        .onAppear(perform: reload)
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            Toggle("Learning", isOn: learningBinding)
                .toggleStyle(.burinSwitch)
            Spacer()
            Text("\(proposals.count) pending")
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
            Button("Reload", action: reload)
                .disabled(isLoading)
        }
        .padding(8)
    }

    private var detailPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let proposal = selectedProposal {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(proposal.title)
                            .font(.burin(BurinFontSize.title, weight: .semibold))
                        Text("\(proposal.source.replacingOccurrences(of: "_", with: " ")) - \(proposal.support) matches")
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button("Accept") { accept(proposal) }
                    Button("Reject", role: .destructive) { reject(proposal) }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Skill")
                        .font(.burin(BurinFontSize.label, weight: .semibold))
                    Text("`.claude/skills/\(proposal.name)/SKILL.md`")
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("When To Use")
                        .font(.burin(BurinFontSize.label, weight: .semibold))
                    Text(proposal.whenToUse)
                        .textSelection(.enabled)
                }

                TextEditor(text: .constant(proposal.body))
                    .font(.system(.body, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .background(BurinColors.sectionBackground)
                    .continuousCornerRadius(BurinCornerRadius.sm)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No proposal selected")
                        .font(.burin(BurinFontSize.title, weight: .semibold))
                    Text("Repeated prompt clusters and tool sequences appear here after they cross the review threshold.")
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                }
                Spacer()
            }
        }
        .padding()
        .frame(minWidth: 560)
    }

    private func proposalRow(_ proposal: PatternLearningProposal) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(proposal.name)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                Spacer()
                Text("\(proposal.support)")
                    .font(.burin(BurinFontSize.label, weight: .semibold))
                    .foregroundColor(BurinColors.accent)
            }
            Text(proposal.title)
                .font(.burin(BurinFontSize.body))
                .lineLimit(2)
            Text(proposal.source.replacingOccurrences(of: "_", with: " "))
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 4)
    }

    private var selectedProposal: PatternLearningProposal? {
        proposals.first { $0.id == selectedProposalID }
    }

    private var learningBinding: Binding<Bool> {
        Binding(
            get: { enabled },
            set: { newValue in
                enabled = newValue
                setEnabled(newValue)
            }
        )
    }

    private func reload() {
        isLoading = true
        Task { @MainActor [projectRoot] in
            let result = await Self.runLearnCommand(projectRoot: projectRoot, action: "list")
            isLoading = false
            guard let payload = result.payload, payload.ok else {
                statusMessage = result.errorText
                return
            }
            proposals = payload.proposals ?? []
            enabled = payload.enabled ?? true
            if selectedProposalID == nil || selectedProposal == nil {
                selectedProposalID = proposals.first?.id
            }
            statusMessage = String(localized: "Loaded learning proposals.")
        }
    }

    private func accept(_ proposal: PatternLearningProposal) {
        Task { @MainActor [projectRoot] in
            let result = await Self.runLearnCommand(
                projectRoot: projectRoot,
                action: "accept",
                args: [proposal.id]
            )
            guard let payload = result.payload, payload.ok else {
                statusMessage = result.errorText
                return
            }
            SkillCatalog.shared.refresh(projectRoot: projectRoot)
            if let skillPath = payload.skillPath {
                statusMessage = String(localized: "Accepted \(proposal.name) at \(skillPath).")
            } else {
                statusMessage = String(localized: "Accepted \(proposal.name) at the skill root.")
            }
            reload()
        }
    }

    private func reject(_ proposal: PatternLearningProposal) {
        Task { @MainActor [projectRoot] in
            let result = await Self.runLearnCommand(
                projectRoot: projectRoot,
                action: "reject",
                args: [proposal.id]
            )
            guard let payload = result.payload, payload.ok else {
                statusMessage = result.errorText
                return
            }
            statusMessage = String(localized: "Rejected \(proposal.name).")
            reload()
        }
    }

    private func setEnabled(_ value: Bool) {
        Task { @MainActor [projectRoot] in
            let result = await Self.runLearnCommand(
                projectRoot: projectRoot,
                action: value ? "on" : "off"
            )
            guard let payload = result.payload, payload.ok else {
                enabled = !value
                statusMessage = result.errorText
                return
            }
            enabled = payload.enabled ?? value
            statusMessage = value ? String(localized: "Learning is on.") : String(localized: "Learning is off.")
        }
    }

    private static func runLearnCommand(
        projectRoot: String,
        action: String,
        args: [String] = []
    ) async -> LearnCommandResult {
        let raw = await ConversationManager.runLearnPipeline(
            projectRoot: projectRoot,
            action: action,
            args: args,
            outputFormat: "json"
        )
        guard let data = raw.data(using: .utf8) else {
            return LearnCommandResult(payload: nil, errorText: "learn: failed to decode response.")
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        if let payload = try? decoder.decode(LearnCommandPayload.self, from: data) {
            return LearnCommandResult(payload: payload, errorText: payload.error ?? raw)
        }
        return LearnCommandResult(payload: nil, errorText: raw)
    }
}

private struct LearnCommandResult {
    var payload: LearnCommandPayload?
    var errorText: String
}

private struct LearnCommandPayload: Decodable {
    var ok: Bool
    var enabled: Bool?
    var proposals: [PatternLearningProposal]?
    var skillPath: String?
    var error: String?
}
