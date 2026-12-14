//
//  CrystallizationInboxSidebarView.swift
//  burin
//
//  Sidebar surface for the workflow-crystallization review inbox (#276).
//  Layout mirrors `BackgroundTaskSidebarView`: header + status pills, then
//  a `NavigationSplitView` with a list column on the left and the candidate
//  or context-pack detail on the right. Imports run via
//  `CrystallizationInboxStore`.
//

import AppKit
import SwiftUI
import BurinCore

struct CrystallizationInboxSidebarView: View {
    @ObservedObject var store: CrystallizationInboxStore
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        VStack(spacing: 0) {
            header

            if store.items.isEmpty {
                emptyState
            } else {
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    candidateList
                } detail: {
                    detailColumn
                }
                .navigationSplitViewStyle(.balanced)
            }
        }
        .alert(
            L10n.CrystallizationReview.importErrorTitle,
            isPresented: errorAlertBinding,
            presenting: store.lastError
        ) { _ in
            Button("OK", role: .cancel) { store.clearError() }
        } message: { message in
            Text(message)
        }
    }

    private var errorAlertBinding: Binding<Bool> {
        Binding(
            get: { store.lastError != nil },
            set: { newValue in if !newValue { store.clearError() } }
        )
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: BurinSpacing.sm) {
            Text(L10n.CrystallizationReview.header)
                .font(.burin(BurinFontSize.headline, weight: .semibold))

            Spacer()

            Toggle(L10n.CrystallizationReview.showHiddenToggle, isOn: hiddenToggleBinding)
                .toggleStyle(.burinSwitch)
                .controlSize(.mini)
                .help(L10n.CrystallizationReview.showHiddenHelp)

            Button(action: { store.refresh() }, label: {
                Image(systemName: "arrow.clockwise")
                    .font(.burin(BurinFontSize.body))
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .disabled(store.isLoading)
            .help(L10n.CrystallizationReview.refreshButton)
            .accessibilityLabel(L10n.CrystallizationReview.refreshButton)

            Menu(L10n.CrystallizationReview.importButton) {
                Button(L10n.CrystallizationReview.importBundleAction, action: chooseBundleDialog)
                Button(L10n.CrystallizationReview.importContextPackAction, action: chooseContextPackDialog)
            }
            .menuStyle(.borderlessButton)
            .controlSize(.small)
            .accessibilityIdentifier("crystallization.importMenu")
        }
        .padding(.horizontal, BurinSpacing.md)
        .padding(.vertical, BurinSpacing.sm)
        .borderBottom()
    }

    private var hiddenToggleBinding: Binding<Bool> {
        Binding(
            get: { store.includeHiddenDecisions },
            set: { newValue in
                store.includeHiddenDecisions = newValue
                store.refresh()
            }
        )
    }

    // MARK: - Empty state

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "rectangle.stack.badge.plus")
                .font(.system(size: 26))
                .foregroundColor(.secondary.opacity(0.45))
            Text(L10n.CrystallizationReview.inboxEmptyTitle)
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
            Text(L10n.CrystallizationReview.inboxEmptyMessage)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            HStack(spacing: 6) {
                Button(L10n.CrystallizationReview.importBundleAction, action: chooseBundleDialog)
                    .buttonStyle(.burinPrimary)
                    .controlSize(.small)
                Button(L10n.CrystallizationReview.importContextPackAction, action: chooseContextPackDialog)
                    .buttonStyle(.burinStandard)
                    .controlSize(.small)
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, BurinSpacing.lg)
    }

    // MARK: - List

    private var candidateList: some View {
        List(store.items, selection: selectionBinding) { item in
            CrystallizationInboxRow(item: item, decision: store.decision(for: item))
                .tag(item.id)
        }
        .listStyle(.sidebar)
    }

    private var selectionBinding: Binding<String?> {
        Binding(
            get: { store.selectedID },
            set: { store.selectedID = $0 }
        )
    }

    // MARK: - Detail

    @ViewBuilder
    private var detailColumn: some View {
        switch store.selectedItem {
        case .workflow(let entry):
            CrystallizationCandidateDetailView(entry: entry, store: store)
        case .contextPack(let entry):
            ContextPackSuggestionDetailView(entry: entry, store: store)
        case .none:
            VStack {
                Spacer()
                Text(L10n.CrystallizationReview.detailEmpty)
                    .font(.burin(BurinFontSize.bodyLarge))
                    .foregroundColor(.secondary)
                Spacer()
            }
        }
    }

    // MARK: - File chooser

    private func chooseBundleDialog() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Import"
        panel.message = L10n.CrystallizationReview.importBundleAction
        if panel.runModal() == .OK, let url = panel.url {
            store.importBundle(at: url.path)
        }
    }

    private func chooseContextPackDialog() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        panel.prompt = "Import"
        panel.message = L10n.CrystallizationReview.importContextPackAction
        if panel.runModal() == .OK, let url = panel.url {
            store.importContextPackSuggestion(at: url.path)
        }
    }
}

// MARK: - Row

struct CrystallizationInboxRow: View {
    let item: CrystallizationInboxItem
    let decision: CrystallizationDecisionEntry?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                kindBadge
                Text(item.displayTitle)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .lineLimit(1)
                Spacer()
                Text(confidenceText)
                    .font(.burin(BurinFontSize.micro, weight: .semibold))
                    .foregroundColor(.secondary)
            }
            HStack(spacing: 6) {
                Text(subtitleText)
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Spacer()
                if item.source == .manualImport {
                    Text("imported")
                        .font(.burin(BurinFontSize.micro))
                        .foregroundColor(.secondary)
                }
            }
            HStack(spacing: 4) {
                ForEach(chips) { chip in
                    chipView(text: chip.text, color: chip.color)
                }
                Spacer()
                if let decision { decisionBadge(decision) }
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var kindBadge: some View {
        switch item {
        case .workflow(let entry):
            workflowKindBadge(kind: entry.record.manifest.kind)
        case .contextPack:
            staticBadge(
                label: L10n.CrystallizationReview.kindContextPack,
                color: BurinColors.reasoning
            )
        }
    }

    private func workflowKindBadge(kind: CrystallizationBundleKind) -> some View {
        let label: String
        let color: Color
        switch kind {
        case .candidate:
            label = L10n.CrystallizationReview.kindCandidate
            color = BurinColors.accent
        case .planOnly:
            label = L10n.CrystallizationReview.kindPlanOnly
            color = .green
        case .rejected:
            label = L10n.CrystallizationReview.kindRejected
            color = .red
        }
        return staticBadge(label: label, color: color)
    }

    private func staticBadge(label: String, color: Color) -> some View {
        Text(label)
            .font(.burin(BurinFontSize.micro, weight: .bold))
            .foregroundColor(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color)
            .continuousCornerRadius(BurinCornerRadius.xs)
    }

    private var confidenceText: String {
        switch item {
        case .workflow(let entry):
            return L10n.CrystallizationReview.confidencePercent(entry.record.manifest.confidence)
        case .contextPack(let entry):
            return L10n.CrystallizationReview.confidencePercent(entry.record.suggestion.confidence)
        }
    }

    private var subtitleText: String {
        switch item {
        case .workflow(let entry):
            let manifest = entry.record.manifest
            return manifest.workflow.packageName.isEmpty ? manifest.workflow.name : manifest.workflow.packageName
        case .contextPack(let entry):
            return entry.record.suggestion.candidateManifest.owner.isEmpty
                ? entry.record.suggestion.candidateManifest.name
                : entry.record.suggestion.candidateManifest.owner
        }
    }

    private struct Chip: Identifiable {
        let id: String
        let text: String
        let color: Color
    }

    private var chips: [Chip] {
        switch item {
        case .workflow(let entry):
            let manifest = entry.record.manifest
            var values: [Chip] = []
            if CrystallizationCompositionOrigin.isCompositionDerived(manifest: manifest) {
                values.append(Chip(
                    id: "composition",
                    text: L10n.CrystallizationReview.compositionBadge,
                    color: .teal
                ))
            }
            values.append(Chip(
                id: "det",
                text: "\(manifest.deterministicSteps.count) det",
                color: BurinColors.accent
            ))
            if manifest.hasFuzzySteps {
                values.append(Chip(
                    id: "fuzzy",
                    text: "\(manifest.fuzzySteps.count) fuzzy",
                    color: .orange
                ))
            }
            values.append(Chip(
                id: "shadow",
                text: manifest.shadow.pass ? "shadow ok" : "shadow fail",
                color: manifest.shadow.pass ? .green : .red
            ))
            return values
        case .contextPack(let entry):
            let manifest = entry.record.suggestion.candidateManifest
            return [
                Chip(id: "queries", text: "\(manifest.includedQueries.count) queries", color: BurinColors.accent),
                Chip(
                    id: "docs",
                    text: "\(manifest.includedDocs.count) docs",
                    color: BurinColors.reasoning
                )
            ]
        }
    }

    private func chipView(text: String, color: Color) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.micro, weight: .medium))
            .foregroundColor(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.12))
            .continuousCornerRadius(BurinCornerRadius.xs)
    }

    @ViewBuilder
    private func decisionBadge(_ entry: CrystallizationDecisionEntry) -> some View {
        switch entry.decision {
        case .accepted:
            chipView(text: L10n.CrystallizationReview.decisionAcceptedBadge, color: .green)
        case .rejected:
            chipView(text: L10n.CrystallizationReview.decisionRejectedBadge, color: .red)
        case .snoozed(let until):
            chipView(
                text: L10n.CrystallizationReview.decisionSnoozedBadge(until),
                color: .orange
            )
        }
    }
}
