//
//  DashboardHomeView.swift
//  burin
//

import SwiftUI
import AppKit
import BurinCore

struct DashboardHomeView: View {
    @ObservedObject var viewModel: DashboardViewModel
    let projectRoot: String?
    let onOpenTaskCanvas: (String, DashboardCard) -> Void

    @State private var activeDraft: DashboardCardDraft?
    @State private var activeWidget: DashboardWidgetPreview?

    var body: some View {
        VStack(spacing: 0) {
            header
            PanelBoundaryDivider()
            content
        }
        .background(BurinColors.surfaceChrome.opacity(0.55))
        .task(id: projectRoot) {
            viewModel.configure(projectRoot: projectRoot)
        }
        .onAppear {
            DashboardWidgetRuntime.shared.setHomeVisible(projectRoot != nil)
        }
        .onChange(of: projectRoot) { _, newValue in
            DashboardWidgetRuntime.shared.setHomeVisible(newValue != nil)
        }
        .onDisappear {
            activeWidget = nil
            DashboardWidgetRuntime.shared.setHomeVisible(false)
        }
        .sheet(item: $activeDraft) { draft in
            DashboardCardDraftSheet(
                draft: draft,
                validation: viewModel.validationError(for:),
                onSave: { savedDraft in
                    if viewModel.save(savedDraft) {
                        activeDraft = nil
                    }
                },
                onCancel: {
                    activeDraft = nil
                }
            )
        }
        .sheet(item: $activeWidget) { widget in
            DashboardWidgetSheet(manifest: widget.manifest, onClose: { activeWidget = nil })
        }
    }

    private var header: some View {
        HStack(spacing: BurinSpacing.md) {
            Image(systemName: "house.fill")
                .font(.burin(BurinFontSize.title, weight: .semibold))
                .foregroundColor(BurinColors.accent)
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(viewModel.document?.title ?? "Burin Home")
                    .font(.burin(BurinFontSize.title, weight: .semibold))
                if let projectRoot {
                    Text(URL(fileURLWithPath: projectRoot).lastPathComponent)
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                }
            }

            Spacer()

            if let document = viewModel.document {
                Text("Updated \(document.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            }

            if FeatureFlags.shared.isVisible(.dashboardFixtureImporter) {
                Button(action: { _ = viewModel.importStartMyDayFixtures() }, label: {
                    Image(systemName: "tray.and.arrow.down")
                        .frame(width: 28, height: 28)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .disabled(projectRoot == nil)
                .help("Import Start My Day fixture feed")
                .accessibilityLabel("Import Start My Day fixture feed")
            }

            Button(action: { viewModel.reload() }, label: {
                Image(systemName: "arrow.clockwise")
                    .frame(width: 28, height: 28)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .help("Reload dashboard")

            Menu {
                ForEach(DashboardEditableCardKind.allCases) { kind in
                    Button("Add \(kind.title)") {
                        activeDraft = viewModel.makeCreateDraft(kind: kind)
                    }
                }
            } label: {
                Label("Add", systemImage: "plus")
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .padding(.horizontal, BurinSpacing.sm)
                    .frame(height: 28)
            }
            .menuStyle(.borderlessButton)
            .disabled(projectRoot == nil)
        }
        .padding(.horizontal, BurinSpacing.lg)
        .padding(.vertical, BurinSpacing.md)
        .background(Color.clear)
    }

    @ViewBuilder
    private var content: some View {
        if projectRoot == nil {
            DashboardUnavailableView()
        } else if let document = viewModel.document {
            ScrollView {
                VStack(alignment: .leading, spacing: BurinSpacing.lg) {
                    if let errorMessage = viewModel.errorMessage {
                        DashboardMessageBanner(
                            icon: "exclamationmark.triangle.fill",
                            text: errorMessage,
                            tint: .red
                        )
                    } else if !viewModel.diagnostics.isEmpty {
                        DashboardMessageBanner(
                            icon: "wrench.and.screwdriver.fill",
                            text: String(localized: "\(viewModel.diagnostics.count) dashboard record issue(s) were skipped during load."),
                            tint: .orange
                        )
                    }

                    ForEach(document.sections) { section in
                        DashboardSectionBand(
                            section: section,
                            definition: DashboardHomeDefaults.sectionDefinition(for: section.id),
                            onAdd: { kind in
                                activeDraft = viewModel.makeCreateDraft(kind: kind, sectionID: section.id)
                            },
                            onEdit: { card in
                                activeDraft = viewModel.makeEditDraft(sectionID: section.id, card: card)
                            },
                            onOpenTaskCanvas: { card in
                                onOpenTaskCanvas(section.id, card)
                            },
                            onDelete: { card in
                                if case .bulletin = card.content {
                                    Task { await viewModel.deleteBulletin(sectionID: section.id, cardID: card.id) }
                                } else {
                                    _ = viewModel.deleteCard(sectionID: section.id, cardID: card.id)
                                }
                            },
                            onTaskStatusChange: { card, status in
                                MainActor.assumeIsolated {
                                    _ = viewModel.updateTaskStatus(
                                        sectionID: section.id,
                                        cardID: card.id,
                                        status: status
                                    )
                                }
                            },
                            onJobStatusChange: { card, status in
                                MainActor.assumeIsolated {
                                    _ = viewModel.updateJobStatus(
                                        sectionID: section.id,
                                        cardID: card.id,
                                        status: status
                                    )
                                }
                            },
                            onInboxStateChange: { card, state in
                                MainActor.assumeIsolated {
                                    _ = viewModel.updateInboxState(
                                        sectionID: section.id,
                                        cardID: card.id,
                                        state: state
                                    )
                                }
                            },
                            onDismissInbox: { card in
                                _ = viewModel.dismissInboxCard(sectionID: section.id, cardID: card.id)
                            },
                            onSnoozeInbox: { card in
                                _ = viewModel.snoozeInboxCard(sectionID: section.id, cardID: card.id)
                            },
                            onConvertInboxToTask: { card in
                                guard let task = viewModel.convertInboxToTask(
                                    sectionID: section.id,
                                    cardID: card.id
                                ) else { return }
                                onOpenTaskCanvas(DashboardHomeDefaults.tasksSectionID, task)
                            },
                            onBulletinStateChange: { card, state in
                                Task {
                                    await viewModel.reviewBulletin(
                                        sectionID: section.id,
                                        cardID: card.id,
                                        state: state
                                    )
                                }
                            },
                            onOpenWidget: { card in
                                if let manifest = viewModel.widgetManifest(forCard: card) {
                                    activeWidget = DashboardWidgetPreview(manifest: manifest)
                                }
                            }
                        )
                    }
                }
                .padding(BurinSpacing.lg)
            }
        } else {
            ProgressView()
                .fillFrame()
        }
    }
}

private struct DashboardUnavailableView: View {
    var body: some View {
        VStack(spacing: BurinSpacing.sm) {
            Image(systemName: "folder.badge.questionmark")
                .font(.system(size: 32))
                .foregroundColor(.secondary)
            Text("Open a project to use Burin Home")
                .font(.burin(BurinFontSize.title, weight: .semibold))
            Text("Dashboard state is stored inside the current project.")
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)
        }
        .fillFrame()
    }
}

private struct DashboardMessageBanner: View {
    let icon: String
    let text: String
    let tint: Color

    var body: some View {
        HStack(spacing: BurinSpacing.sm) {
            Image(systemName: icon)
                .foregroundColor(tint)
            Text(text)
                .font(.burin(BurinFontSize.body))
            Spacer()
        }
        .padding(BurinSpacing.md)
        .background(tint.opacity(0.09))
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
                .stroke(tint.opacity(0.22), lineWidth: 1)
        )
        .continuousCornerRadius(BurinCornerRadius.sm)
    }
}

private struct DashboardSectionBand: View {
    let section: DashboardSection
    let definition: DashboardSectionDefinition?
    let onAdd: (DashboardEditableCardKind) -> Void
    let onEdit: (DashboardCard) -> Void
    let onOpenTaskCanvas: (DashboardCard) -> Void
    let onDelete: (DashboardCard) -> Void
    // @Sendable so they can back SwiftUI `Binding(set:)` (whose setter is
    // `@isolated(any) @Sendable`) downstream; the leaf closures hop to the
    // main actor via assumeIsolated. See the status callbacks on the row view.
    let onTaskStatusChange: @Sendable (DashboardCard, DashboardTaskStatus) -> Void
    let onJobStatusChange: @Sendable (DashboardCard, DashboardJobStatus) -> Void
    let onInboxStateChange: @Sendable (DashboardCard, DashboardInboxState) -> Void
    let onDismissInbox: (DashboardCard) -> Void
    let onSnoozeInbox: (DashboardCard) -> Void
    let onConvertInboxToTask: (DashboardCard) -> Void
    let onBulletinStateChange: (DashboardCard, DashboardBulletinState) -> Void
    let onOpenWidget: (DashboardCard) -> Void

    private let columns = [
        GridItem(.adaptive(minimum: 300, maximum: 430), spacing: BurinSpacing.md, alignment: .top)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            HStack(spacing: BurinSpacing.sm) {
                Text(section.title)
                    .font(.burin(BurinFontSize.subheadline, weight: .semibold))
                Text("\(section.cards.count)")
                    .font(.burin(BurinFontSize.micro, weight: .bold))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(BurinColors.surfaceSubtle)
                    .continuousCornerRadius(BurinCornerRadius.sm)
                Spacer()
                if let kind = definition?.preferredCardKind,
                   let actionTitle = definition?.emptyActionTitle {
                    Button(action: { onAdd(kind) }, label: {
                        Label(actionTitle, systemImage: "plus")
                            .font(.burin(BurinFontSize.label, weight: .medium))
                    })
                    .buttonStyle(.plain)
                    .plainButtonHover()
                }
            }

            if section.cards.isEmpty {
                HStack(spacing: BurinSpacing.sm) {
                    Image(systemName: "tray")
                        .foregroundColor(.secondary)
                    Text(definition?.emptyTitle ?? "No cards")
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(BurinSpacing.md)
                .background(BurinColors.surfaceTint)
                .continuousCornerRadius(BurinCornerRadius.sm)
            } else {
                LazyVGrid(columns: columns, alignment: .leading, spacing: BurinSpacing.md) {
                    ForEach(section.cards) { card in
                        DashboardCardTile(
                            card: card,
                            onEdit: { onEdit(card) },
                            onOpenTaskCanvas: { onOpenTaskCanvas(card) },
                            onDelete: { onDelete(card) },
                            onTaskStatusChange: { onTaskStatusChange(card, $0) },
                            onJobStatusChange: { onJobStatusChange(card, $0) },
                            onInboxStateChange: { onInboxStateChange(card, $0) },
                            onDismissInbox: { onDismissInbox(card) },
                            onSnoozeInbox: { onSnoozeInbox(card) },
                            onConvertInboxToTask: { onConvertInboxToTask(card) },
                            onBulletinStateChange: { onBulletinStateChange(card, $0) },
                            onOpenWidget: { onOpenWidget(card) }
                        )
                    }
                }
            }
        }
    }
}

private struct DashboardCardTile: View {
    let card: DashboardCard
    let onEdit: () -> Void
    let onOpenTaskCanvas: () -> Void
    let onDelete: () -> Void
    // These back SwiftUI `Binding(set:)`, whose setter is
    // `@isolated(any) @Sendable`, so they must be Sendable. We use @Sendable
    // rather than the more natural @MainActor because annotating the closure
    // @MainActor crashes swift-frontend 6.3.2 during IRGen when it is
    // reabstracted for the Binding (signal 6 in the closure thunk). The leaf
    // closures hop to the main actor via assumeIsolated, which is sound
    // because SwiftUI invokes the Picker setter on the main actor; all payload
    // types are Sendable.
    let onTaskStatusChange: @Sendable (DashboardTaskStatus) -> Void
    let onJobStatusChange: @Sendable (DashboardJobStatus) -> Void
    let onInboxStateChange: @Sendable (DashboardInboxState) -> Void
    let onDismissInbox: () -> Void
    let onSnoozeInbox: () -> Void
    let onConvertInboxToTask: () -> Void
    let onBulletinStateChange: (DashboardBulletinState) -> Void
    let onOpenWidget: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            HStack(alignment: .top, spacing: BurinSpacing.sm) {
                Image(systemName: iconName)
                    .font(.burin(BurinFontSize.subheadline, weight: .semibold))
                    .foregroundColor(accentColor)
                    .frame(width: 20)

                VStack(alignment: .leading, spacing: 4) {
                    Text(primaryText)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(2)
                    if let secondaryText {
                        Text(secondaryText)
                            .font(.burin(BurinFontSize.body))
                            .foregroundColor(.secondary)
                            .lineLimit(3)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    if isTask {
                        onOpenTaskCanvas()
                    }
                }
                .help(isTask ? "Open task canvas" : primaryText)

                Spacer()

                if isTask {
                    Button(action: onOpenTaskCanvas, label: {
                        Image(systemName: "rectangle.connected.to.line.below")
                            .frame(width: 24, height: 24)
                    })
                    .buttonStyle(.plain)
                    .plainButtonHover()
                    .help("Open task canvas")
                    .accessibilityLabel("Open task canvas")
                }

                Menu {
                    if canEdit {
                        Button("Edit", action: onEdit)
                    }
                    Button("Delete", role: .destructive, action: onDelete)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .chromeIcon()
                }
                .chromeIconMenu()
            }

            controls

            let pills = referencePills
            if !pills.isEmpty {
                HStack(spacing: 6) {
                    ForEach(pills) { pill in
                        if let action = pill.openAction {
                            Button(action: action) {
                                DashboardPill(text: pill.text, tint: pill.tint)
                            }
                            .buttonStyle(.plain)
                            .plainButtonHover()
                            .help("Open sandboxed widget")
                        } else {
                            DashboardPill(text: pill.text, tint: pill.tint)
                        }
                    }
                }
            }
        }
        .padding(BurinSpacing.md)
        .frame(maxWidth: .infinity, minHeight: 116, alignment: .topLeading)
        .background(Color(NSColor.controlBackgroundColor))
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                .stroke(BurinColors.border, lineWidth: 1)
        )
        .continuousCornerRadius(BurinCornerRadius.md)
    }

    @ViewBuilder
    private var controls: some View {
        switch card.content {
        case .task(let task):
            HStack(spacing: BurinSpacing.xs) {
                Picker("Status", selection: taskStatusBinding(task.status)) {
                    ForEach(DashboardTaskStatus.dashboardCases, id: \.self) { status in
                        Text(status.dashboardLabel).tag(status)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                DashboardPill(text: task.priority.dashboardLabel, tint: task.priority.dashboardTint)
                if task.canvasID != nil {
                    DashboardPill(text: String(localized: "Canvas"), tint: BurinColors.accent)
                }
            }
        case .job(let job):
            HStack(spacing: BurinSpacing.xs) {
                Picker("Status", selection: jobStatusBinding(job.status)) {
                    ForEach(DashboardJobStatus.dashboardCases, id: \.self) { status in
                        Text(status.dashboardLabel).tag(status)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
        case .inbox(let inbox):
            VStack(alignment: .leading, spacing: BurinSpacing.xs) {
                HStack(spacing: BurinSpacing.xs) {
                    Picker("State", selection: inboxStateBinding(inbox.state)) {
                        ForEach(DashboardInboxState.dashboardCases, id: \.self) { state in
                            Text(state.dashboardLabel).tag(state)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    DashboardPill(text: inbox.source.dashboardLabel, tint: .secondary)
                    DashboardPill(text: inbox.feedOrigin.dashboardLabel, tint: BurinColors.accent)
                    DashboardPill(text: inbox.priority.dashboardLabel, tint: inbox.priority.dashboardTint)
                    if let confidence = inbox.confidence {
                        DashboardPill(text: "\(Int((confidence * 100).rounded()))%", tint: .secondary)
                    }
                    if let triage = inbox.triage {
                        DashboardPill(text: triage.itemKind.dashboardLabel, tint: BurinColors.accent)
                        if triage.needsReview {
                            DashboardPill(text: String(localized: "Needs review"), tint: .orange)
                        }
                        if let cost = triage.metrics?.costPerItemUSD {
                            DashboardPill(text: String(localized: "\(cost.dashboardUSD)/item"), tint: .secondary)
                        }
                    }
                }
                if let suggestedAction = inbox.suggestedAction, !suggestedAction.isEmpty {
                    Label(suggestedAction, systemImage: "sparkle")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
                if let triage = inbox.triage {
                    triageDetails(triage)
                }
                if let provenance = card.provenance.summary, !provenance.isEmpty {
                    Label(provenance, systemImage: "checkmark.seal")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
                HStack(spacing: BurinSpacing.xs) {
                    Button("Dismiss", action: onDismissInbox)
                        .controlSize(.small)
                        .disabled(inbox.state == .dismissed)
                    Button("Snooze", action: onSnoozeInbox)
                        .controlSize(.small)
                        .disabled(inbox.state == .convertedToTask)
                    Button("Convert", action: onConvertInboxToTask)
                        .controlSize(.small)
                        .disabled(inbox.state == .convertedToTask)
                }
            }
        case .bulletin(let bulletin):
            HStack(spacing: BurinSpacing.xs) {
                DashboardPill(text: bulletin.state.dashboardLabel, tint: BurinColors.accent)
                DashboardPill(text: bulletin.scope.rawValue.capitalized, tint: .secondary)
                if let confidence = bulletin.confidence {
                    DashboardPill(text: confidence.rawValue.capitalized, tint: .secondary)
                }
                if let flag = reviewFlag(for: bulletin) {
                    DashboardPill(text: label(for: flag), tint: .orange)
                }
                if !bulletin.reviewedRecords.isEmpty {
                    DashboardPill(text: String(localized: "\(bulletin.reviewedRecords.count) reviewed"), tint: .secondary)
                }
            }
            if bulletin.state == .pendingReview {
                HStack(spacing: BurinSpacing.xs) {
                    Button("Accept") { onBulletinStateChange(.accepted) }
                        .controlSize(.small)
                    Button("Reject", role: .destructive) { onBulletinStateChange(.rejected) }
                        .controlSize(.small)
                }
            }
        case .info(let info):
            if let detailURL = info.detailURL, !detailURL.isEmpty {
                Text(detailURL)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private func triageDetails(_ triage: DashboardTriageMetadata) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if !triage.evidenceRefs.isEmpty {
                let evidenceLabel = "\(triage.evidenceRefs.count) evidence ref"
                    + (triage.evidenceRefs.count == 1 ? "" : "s")
                Label(evidenceLabel, systemImage: "link")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            }
            if !triage.reviewerSuggestions.isEmpty {
                Label(triage.reviewerSuggestions.prefix(3).joined(separator: ", "), systemImage: "person.2")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            if !triage.labelSuggestions.isEmpty {
                Label(triage.labelSuggestions.prefix(4).joined(separator: ", "), systemImage: "tag")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            if let drift = triage.driftProposal {
                Label(drift.proposedAction, systemImage: "arrow.triangle.branch")
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .foregroundColor(.orange)
                    .lineLimit(2)
            }
            if let metrics = triage.metrics {
                triageMetricsLine(metrics)
            }
            if let reason = triage.verifierReason?.nilIfBlankForDashboard {
                Label(reason, systemImage: "checkmark.shield")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(triage.needsReview ? .orange : .secondary)
                    .lineLimit(2)
            }
        }
    }

    @ViewBuilder
    private func triageMetricsLine(_ metrics: DashboardTriageMetrics) -> some View {
        let summary = [
            metrics.modelTier,
            metrics.escalationRate.map { "esc \($0.dashboardPercent)" },
            metrics.acceptanceRate.map { "accept \($0.dashboardPercent)" },
            metrics.overrideRate.map { "override \($0.dashboardPercent)" }
        ].compactMap(\.self).metadataJoined()
        if !summary.isEmpty {
            Label(summary, systemImage: metrics.escalated ? "arrow.up.forward.circle" : "dollarsign.circle")
                .font(.burin(BurinFontSize.label))
                .foregroundColor(metrics.escalated ? .orange : .secondary)
                .lineLimit(2)
        }
        if let reason = metrics.escalationReason?.nilIfBlankForDashboard {
            Label(reason, systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.orange)
                .lineLimit(2)
        }
    }

    private var primaryText: String {
        switch card.content {
        case .task(let task): return task.title
        case .job(let job): return job.title
        case .inbox(let inbox): return inbox.summary
        case .bulletin(let bulletin): return bulletin.title
        case .info(let info): return info.title
        }
    }

    private var secondaryText: String? {
        switch card.content {
        case .task(let task): return task.summary
        case .job(let job): return job.summary
        case .inbox(let inbox): return inbox.whyItMatters
        case .bulletin(let bulletin): return bulletin.summary
        case .info(let info): return info.body
        }
    }

    private var iconName: String {
        switch card.content {
        case .task: return "checkmark.circle"
        case .job: return "gearshape.2"
        case .inbox: return "tray.full"
        case .bulletin: return "person.text.rectangle"
        case .info: return "info.circle"
        }
    }

    private var accentColor: Color {
        switch card.content {
        case .task: return .green
        case .job: return .orange
        case .inbox: return BurinColors.info
        case .bulletin: return BurinColors.accent
        case .info: return .secondary
        }
    }

    private var canEdit: Bool {
        if case .bulletin = card.content { return false }
        return true
    }

    private var isTask: Bool {
        if case .task = card.content { return true }
        return false
    }

    private var referencePills: [DashboardReferencePill] {
        switch card.content {
        case .task(let task):
            var pills = sourcePills(card.sourceLinks)
            pills += task.githubRefs.map(sourcePill)
            pills += task.slackRefs.map(sourcePill)
            pills += task.widgetRefs.map(widgetPill)
            if let workflowID = task.workflowID {
                pills.append(DashboardReferencePill(
                    id: "workflow-\(workflowID)",
                    text: workflowID,
                    tint: .secondary
                ))
            }
            if !task.runIDs.isEmpty {
                let text = "\(task.runIDs.count) run\(task.runIDs.count == 1 ? "" : "s")"
                pills.append(DashboardReferencePill(id: "runs", text: text, tint: .secondary))
            }
            return pills.deduplicatedByID
        case .inbox(let inbox):
            return (sourcePills(card.sourceLinks)
                + inbox.relatedRefs.map(relatedPill)
                + card.widgetRefs.map(widgetPill))
                .deduplicatedByID
        default:
            return (sourcePills(card.sourceLinks) + card.widgetRefs.map(widgetPill)).deduplicatedByID
        }
    }

    private func sourcePills(_ refs: [DashboardExternalRef]) -> [DashboardReferencePill] {
        refs.map(sourcePill)
    }

    private func sourcePill(_ ref: DashboardExternalRef) -> DashboardReferencePill {
        DashboardReferencePill(
            id: "source-\(ref.id)",
            text: ref.label ?? ref.kind.dashboardLabel,
            tint: ref.kind.dashboardTint,
            openAction: ref.openURL.map { url in { _ = NSWorkspace.shared.open(url) } }
        )
    }

    private func relatedPill(_ ref: DashboardRelatedRef) -> DashboardReferencePill {
        DashboardReferencePill(
            id: "related-\(ref.id)",
            text: ref.label ?? ref.kind.dashboardLabel,
            tint: .secondary,
            openAction: ref.openURL.map { url in { _ = NSWorkspace.shared.open(url) } }
        )
    }

    private func widgetPill(_ widget: DashboardWidgetRef) -> DashboardReferencePill {
        DashboardReferencePill(
            id: "widget-\(widget.id)",
            text: widget.kind == .web ? "Open: \(widget.title)" : widget.title,
            tint: BurinColors.accent,
            openAction: widget.kind == .web ? onOpenWidget : nil
        )
    }

    private func taskStatusBinding(_ status: DashboardTaskStatus) -> Binding<DashboardTaskStatus> {
        Binding(get: { status }, set: onTaskStatusChange)
    }

    private func jobStatusBinding(_ status: DashboardJobStatus) -> Binding<DashboardJobStatus> {
        Binding(get: { status }, set: onJobStatusChange)
    }

    private func inboxStateBinding(_ state: DashboardInboxState) -> Binding<DashboardInboxState> {
        Binding(get: { state }, set: onInboxStateChange)
    }

    private func reviewFlag(for bulletin: BulletinCard) -> AgentMemoryReviewFlag? {
        AgentMemoryReviewFlag.of(reviewAfter: bulletin.reviewAfter, expiresAt: bulletin.expiresAt)
    }

    private func label(for flag: AgentMemoryReviewFlag) -> String {
        switch flag {
        case .expired: return String(localized: "Expired")
        case .reviewDue: return String(localized: "Review due")
        }
    }
}

private struct DashboardReferencePill: Identifiable {
    let id: String
    let text: String
    let tint: Color
    let openAction: (() -> Void)?

    init(id: String, text: String, tint: Color, openAction: (() -> Void)? = nil) {
        self.id = id
        self.text = text
        self.tint = tint
        self.openAction = openAction
    }
}

private extension Array where Element == DashboardReferencePill {
    var deduplicatedByID: [DashboardReferencePill] {
        var seen: Set<String> = []
        return filter { seen.insert($0.id).inserted }
    }
}

private struct DashboardPill: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(.burin(BurinFontSize.micro, weight: .bold))
            .foregroundColor(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(tint.opacity(0.12))
            .continuousCornerRadius(BurinCornerRadius.sm)
            .lineLimit(1)
    }
}

private struct DashboardCardDraftSheet: View {
    @State private var draft: DashboardCardDraft
    let validation: (DashboardCardDraft) -> String?
    let onSave: (DashboardCardDraft) -> Void
    let onCancel: () -> Void

    init(
        draft: DashboardCardDraft,
        validation: @escaping (DashboardCardDraft) -> String?,
        onSave: @escaping (DashboardCardDraft) -> Void,
        onCancel: @escaping () -> Void
    ) {
        _draft = State(initialValue: draft)
        self.validation = validation
        self.onSave = onSave
        self.onCancel = onCancel
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(draft.isEditing ? String(localized: "Edit \(draft.kind.title)") : String(localized: "Add \(draft.kind.title)"))
                    .font(.burin(BurinFontSize.title, weight: .semibold))
                Spacer()
            }
            .padding(BurinSpacing.lg)

            Divider()

            Form {
                switch draft.kind {
                case .task:
                    TextField("Title", text: $draft.title)
                    TextField("Summary", text: $draft.summary, axis: .vertical)
                    Picker("Status", selection: $draft.taskStatus) {
                        ForEach(DashboardTaskStatus.dashboardCases, id: \.self) {
                            Text($0.dashboardLabel).tag($0)
                        }
                    }
                    Picker("Priority", selection: $draft.priority) {
                        ForEach(DashboardPriority.dashboardCases, id: \.self) {
                            Text($0.dashboardLabel).tag($0)
                        }
                    }
                case .inbox:
                    TextField("Summary", text: $draft.summary, axis: .vertical)
                    TextField("Why it matters", text: $draft.inboxWhyItMatters, axis: .vertical)
                    TextField("Suggested action", text: $draft.inboxSuggestedAction, axis: .vertical)
                    TextField("Confidence 0-1", text: $draft.inboxConfidence)
                    Picker("Source", selection: $draft.inboxSource) {
                        ForEach(DashboardInboxSource.dashboardCases, id: \.self) {
                            Text($0.dashboardLabel).tag($0)
                        }
                    }
                    Picker("Feed", selection: $draft.inboxFeedOrigin) {
                        ForEach(DashboardInboxFeedOrigin.dashboardCases, id: \.self) {
                            Text($0.dashboardLabel).tag($0)
                        }
                    }
                    Picker("State", selection: $draft.inboxState) {
                        ForEach(DashboardInboxState.dashboardCases, id: \.self) {
                            Text($0.dashboardLabel).tag($0)
                        }
                    }
                    Picker("Priority", selection: $draft.priority) {
                        ForEach(DashboardPriority.dashboardCases, id: \.self) {
                            Text($0.dashboardLabel).tag($0)
                        }
                    }
                case .job:
                    TextField("Title", text: $draft.title)
                    TextField("Summary", text: $draft.summary, axis: .vertical)
                    Picker("Status", selection: $draft.jobStatus) {
                        ForEach(DashboardJobStatus.dashboardCases, id: \.self) {
                            Text($0.dashboardLabel).tag($0)
                        }
                    }
                case .info:
                    TextField("Title", text: $draft.title)
                    TextField("Detail URL", text: $draft.detailURL)
                    TextEditor(text: $draft.body)
                        .font(.burin(BurinFontSize.body))
                        .frame(minHeight: 110)
                case .widget:
                    TextField("Title", text: $draft.title)
                    TextField("Widget ID (a-z0-9._-)", text: $draft.widgetID)
                        .disableAutocorrection(true)
                    TextField("Version", text: $draft.widgetVersion)
                    TextField("Summary (visible to agents)", text: $draft.summary, axis: .vertical)
                    TextField("Fallback text (shown if rendering fails)", text: $draft.widgetFallback, axis: .vertical)
                    Toggle("Allow host bridge", isOn: $draft.widgetAllowsHostBridge)
                    Text("HTML body")
                        .font(.burin(BurinFontSize.label, weight: .semibold))
                    TextEditor(text: $draft.widgetHTML)
                        .font(.burin(BurinFontSize.body, design: .monospaced))
                        .frame(minHeight: 160)
                }
            }
            .formStyle(.grouped)
            .padding(BurinSpacing.md)

            if let validationMessage = validation(draft) {
                Text(validationMessage)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, BurinSpacing.lg)
            }

            HStack {
                Spacer()
                Button(L10n.Common.cancel, action: onCancel)
                    .buttonStyle(.burinStandard)
                Button(draft.isEditing ? "Save" : "Create") {
                    onSave(draft)
                }
                .buttonStyle(.burinPrimary)
                .keyboardShortcut(.defaultAction)
                .disabled(validation(draft) != nil)
            }
            .padding(BurinSpacing.lg)
        }
        .frame(width: 460)
        .frame(minHeight: 360)
    }
}
