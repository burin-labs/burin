//
//  ContextPackSuggestionDetailView.swift
//  burin
//
//  Detail surface for a `_type: "context_pack_suggestion"` artifact (issue
//  #276). Layout mirrors `CrystallizationCandidateDetailView` so reviewers
//  do not have to context-switch between workflow and context-pack review:
//  same metadata grid, same chip blocks, same accept/reject/snooze block.
//

import AppKit
import SwiftUI
import BurinCore

struct ContextPackSuggestionDetailView: View {
    let entry: ContextPackInboxEntry
    @ObservedObject var store: CrystallizationInboxStore

    private var suggestion: ContextPackSuggestion { entry.record.suggestion }
    private var manifest: ContextPackManifest { suggestion.candidateManifest }
    private var item: CrystallizationInboxItem { .contextPack(entry) }
    private var existingDecision: CrystallizationDecisionEntry? { store.decision(for: item) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BurinSpacing.md) {
                titleBlock
                metadataGrid
                if !manifest.triggers.isEmpty { triggersSection }
                if !manifest.includedQueries.isEmpty { queriesSection }
                if !manifest.includedDocs.isEmpty { docsSection }
                if !manifest.includedTools.isEmpty { toolsSection }
                if !manifest.outputSlots.isEmpty { outputSlotsSection }
                CrystallizationDetailChipBlock(
                    title: L10n.CrystallizationReview.capabilitiesSection,
                    values: manifest.capabilities,
                    color: BurinColors.accent
                )
                CrystallizationDetailChipBlock(
                    title: L10n.CrystallizationReview.secretsSection,
                    values: manifest.secrets.map(\.name),
                    color: .orange
                )
                if let fallback = manifest.fallbackInstructions, !fallback.isEmpty {
                    CrystallizationDetailSectionCard(title: L10n.CrystallizationReview.contextPackFallbackLabel) {
                        Text(fallback)
                            .font(.burin(BurinFontSize.body))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
                savingsSection
                if !suggestion.evidence.isEmpty { evidenceSection }
                if !suggestion.riskPrivacyNotes.isEmpty {
                    CrystallizationDetailListBlock(
                        title: L10n.CrystallizationReview.contextPackRiskSection,
                        accent: .orange,
                        items: suggestion.riskPrivacyNotes
                    )
                }
                CrystallizationDecisionBlock(
                    decision: existingDecision,
                    onClear: { store.clearDecision(for: item) }
                )
                actionsBlock
            }
            .padding(BurinSpacing.md)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Sections

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(suggestion.title.isEmpty ? manifest.name : suggestion.title)
                    .font(.burin(BurinFontSize.headline, weight: .semibold))
                Spacer()
                Text(L10n.CrystallizationReview.kindContextPack)
                    .font(.burin(BurinFontSize.micro, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(BurinColors.reasoning)
                    .continuousCornerRadius(BurinCornerRadius.xs)
            }
            Text(suggestion.suggestionId)
                .font(.burin(BurinFontSize.micro, design: .monospaced))
                .foregroundColor(.secondary)
                .textSelection(.enabled)
        }
    }

    private var metadataGrid: some View {
        VStack(alignment: .leading, spacing: 6) {
            CrystallizationMetadataRow(
                label: L10n.CrystallizationReview.contextPackOwnerLabel,
                value: manifest.owner
            )
            CrystallizationMetadataRow(
                label: L10n.CrystallizationReview.contextPackRecommendedArtifactLabel,
                value: suggestion.recommendedArtifact
            )
            CrystallizationMetadataRow(
                label: L10n.CrystallizationReview.confidenceLabel,
                value: L10n.CrystallizationReview.confidencePercent(suggestion.confidence)
            )
            CrystallizationMetadataRow(
                label: L10n.CrystallizationReview.contextPackRefreshLabel,
                value: refreshSummary
            )
            CrystallizationMetadataRow(
                label: L10n.CrystallizationReview.generatedAtLabel,
                value: suggestion.createdAt
            )
            if let description = manifest.description, !description.isEmpty {
                Text(description)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var refreshSummary: String {
        var parts = [manifest.refreshPolicy.mode]
        if let interval = manifest.refreshPolicy.interval, !interval.isEmpty { parts.append("interval=\(interval)") }
        if let stale = manifest.refreshPolicy.staleAfter, !stale.isEmpty { parts.append("stale_after=\(stale)") }
        return parts.metadataJoined()
    }

    private var triggersSection: some View {
        CrystallizationDetailSectionCard(title: L10n.CrystallizationReview.contextPackTriggersSection) {
            ForEach(manifest.triggers, id: \.self) { trigger in
                HStack(spacing: 6) {
                    Text(trigger.kind)
                        .font(.burin(BurinFontSize.body, weight: .medium, design: .monospaced))
                    if let source = trigger.source { Text("source=\(source)").font(.burin(BurinFontSize.micro, design: .monospaced)).foregroundColor(.secondary) }
                    if let hint = trigger.matchHint { Text("hint=\(hint)").font(.burin(BurinFontSize.micro, design: .monospaced)).foregroundColor(.secondary) }
                    Spacer()
                }
            }
        }
    }

    private var queriesSection: some View {
        CrystallizationDetailSectionCard(title: L10n.CrystallizationReview.contextPackQueriesSection) {
            ForEach(manifest.includedQueries) { query in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(query.label ?? query.rawId)
                            .font(.burin(BurinFontSize.body, weight: .medium))
                        if let provider = query.provider {
                            Text("[\(provider)]").font(.burin(BurinFontSize.micro)).foregroundColor(.secondary)
                        }
                        Spacer()
                        if let slot = query.outputSlot {
                            Text("→ \(slot)").font(.burin(BurinFontSize.micro)).foregroundColor(.secondary)
                        }
                    }
                    Text(query.query)
                        .font(.burin(BurinFontSize.micro, design: .monospaced))
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var docsSection: some View {
        CrystallizationDetailSectionCard(title: L10n.CrystallizationReview.contextPackDocsSection) {
            ForEach(manifest.includedDocs) { doc in
                HStack(spacing: 6) {
                    Text(doc.title ?? doc.rawId)
                        .font(.burin(BurinFontSize.body, weight: .medium))
                    Spacer()
                    if let url = doc.url {
                        Button {
                            if let url = URL(string: url) { NSWorkspace.shared.open(url) }
                        } label: {
                            Label(url, systemImage: "link")
                                .font(.burin(BurinFontSize.micro))
                        }
                        .buttonStyle(.plain)
                    } else if let path = doc.path {
                        Text(path).font(.burin(BurinFontSize.micro, design: .monospaced)).foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    private var toolsSection: some View {
        CrystallizationDetailSectionCard(title: L10n.CrystallizationReview.contextPackToolsSection) {
            ForEach(manifest.includedTools, id: \.self) { tool in
                HStack(spacing: 6) {
                    Text(tool.name).font(.burin(BurinFontSize.body, weight: .medium, design: .monospaced))
                    if let cap = tool.capability {
                        Text("[\(cap)]").font(.burin(BurinFontSize.micro)).foregroundColor(.secondary)
                    }
                    if tool.deterministic {
                        Text("deterministic")
                            .font(.burin(BurinFontSize.micro, weight: .semibold))
                            .foregroundColor(BurinColors.accent)
                    }
                    Spacer()
                }
            }
        }
    }

    private var outputSlotsSection: some View {
        CrystallizationDetailSectionCard(title: L10n.CrystallizationReview.contextPackOutputsSection) {
            ForEach(manifest.outputSlots, id: \.self) { slot in
                HStack(spacing: 6) {
                    Text(slot.name).font(.burin(BurinFontSize.body, weight: .medium, design: .monospaced))
                    if let kind = slot.artifactKind {
                        Text(kind).font(.burin(BurinFontSize.micro)).foregroundColor(.secondary)
                    }
                    Spacer()
                }
            }
        }
    }

    private var savingsSection: some View {
        CrystallizationDetailSectionCard(title: L10n.CrystallizationReview.contextPackSavingsSection) {
            VStack(alignment: .leading, spacing: 4) {
                CrystallizationMetadataRow(
                    label: L10n.CrystallizationReview.contextPackOccurrencesLabel,
                    value: "\(suggestion.estimatedSavings.occurrences)"
                )
                CrystallizationMetadataRow(
                    label: L10n.CrystallizationReview.contextPackTimeSavedLabel,
                    value: "\(suggestion.estimatedSavings.estimatedTimeSavedMs)"
                )
                CrystallizationMetadataRow(
                    label: L10n.CrystallizationReview.contextPackCostSavedLabel,
                    value: String(format: "$%.4f", suggestion.estimatedSavings.estimatedCostSavedUsd)
                )
            }
        }
    }

    private var evidenceSection: some View {
        CrystallizationDetailSectionCard(title: L10n.CrystallizationReview.contextPackEvidenceSection) {
            ForEach(suggestion.evidence) { evidence in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(evidence.kind).font(.burin(BurinFontSize.body, weight: .medium))
                        if let provider = evidence.provider {
                            Text("[\(provider)]").font(.burin(BurinFontSize.micro)).foregroundColor(.secondary)
                        }
                        Spacer()
                        if let cost = evidence.estimatedCostUsd {
                            Text(String(format: "$%.4f", cost))
                                .font(.burin(BurinFontSize.micro, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                    }
                    Text(evidence.redactedSummary)
                        .font(.burin(BurinFontSize.micro))
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var actionsBlock: some View {
        HStack(spacing: BurinSpacing.sm) {
            Button {
                CrystallizationDetailActions.openFileInEditor(entry.path)
            } label: {
                Label("Open suggestion JSON", systemImage: "doc.plaintext")
            }
            .buttonStyle(.burinStandard)
            .controlSize(.regular)
            .accessibilityIdentifier("contextPack.openSuggestion")
            Spacer()
            Menu(L10n.CrystallizationReview.snoozeMenuTitle) {
                Button(L10n.CrystallizationReview.snoozeOneDay) {
                    store.snoozeItem(item, until: Date().addingTimeInterval(60 * 60 * 24))
                }
                Button(L10n.CrystallizationReview.snoozeOneWeek) {
                    store.snoozeItem(item, until: Date().addingTimeInterval(60 * 60 * 24 * 7))
                }
                Button(L10n.CrystallizationReview.snoozeOneMonth) {
                    store.snoozeItem(item, until: Date().addingTimeInterval(60 * 60 * 24 * 30))
                }
            }
            .menuStyle(.borderlessButton)
            .controlSize(.small)
            .accessibilityIdentifier("contextPack.snoozeMenu")
            Button {
                store.rejectItem(item, reason: nil)
            } label: {
                Label(L10n.CrystallizationReview.rejectButton, systemImage: "xmark.circle")
            }
            .buttonStyle(.burinStandard)
            .controlSize(.regular)
            .accessibilityIdentifier("contextPack.reject")
            Button {
                _ = store.acceptContextPack(entry: entry)
            } label: {
                Label(L10n.CrystallizationReview.acceptContextPackButton, systemImage: "checkmark.circle")
            }
            .buttonStyle(.burinPrimary)
            .controlSize(.regular)
            .accessibilityIdentifier("contextPack.accept")
        }
        .padding(.top, BurinSpacing.xs)
    }
}
