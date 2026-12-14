//
//  DlqBrowserView.swift
//  burin
//
//  DLQ tab body for the project sidebar. Owns the counts-by-class summary
//  card, the trigger/provider/class/time filter bar, the multi-select list
//  with bulk replay/purge actions, and the per-entry detail pane (replay,
//  replay accepting drift, export as conformance fixture).
//

import SwiftUI

struct DlqBrowserView: View {
    @ObservedObject var store: HarnOrchestratorSidebarStore
    @State private var pendingBulkAction: BulkAction?
    @State private var lastBulkOutcome: HarnDlqBulkOutcome?
    @State private var exportFailureMessage: String?

    enum BulkAction: Identifiable {
        case replay
        case purge

        var id: String {
            switch self {
            case .replay: return "replay"
            case .purge: return "purge"
            }
        }

        var title: String {
            switch self {
            case .replay: return String(localized: "Replay all selected events?")
            case .purge: return String(localized: "Purge all selected DLQ entries?")
            }
        }

        var detail: String {
            switch self {
            case .replay:
                return "Each selected event will be re-dispatched sequentially. Trigger rate-limit and cost budgets still apply."
            case .purge:
                return "Selected DLQ entries will be discarded permanently. The underlying events are not replayed."
            }
        }

        var confirmationLabel: String {
            switch self {
            case .replay: return "Replay"
            case .purge: return "Purge"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            DlqSummaryCard(counts: store.dlqCountsByErrorClass, total: store.dlqEntries.count)
                .padding(.horizontal, BurinSpacing.md)
                .padding(.top, BurinSpacing.sm)

            DlqFilterBar(
                trigger: bindingForTrigger,
                provider: bindingForProvider,
                errorClass: bindingForErrorClass,
                timeWindow: bindingForTimeWindow,
                triggers: store.dlqAvailableTriggers,
                providers: store.dlqAvailableProviders,
                classes: store.dlqAvailableErrorClasses,
                isActive: store.dlqFilter.isActive,
                onClear: { store.resetDlqFilter() }
            )
            .padding(.horizontal, BurinSpacing.md)
            .padding(.top, BurinSpacing.sm)

            DlqBulkActionBar(
                selectedCount: visibleSelectedCount,
                onReplay: { pendingBulkAction = .replay },
                onPurge: { pendingBulkAction = .purge },
                onClear: { store.dlqMultiSelection.removeAll() }
            )
            .padding(.horizontal, BurinSpacing.md)
            .padding(.top, BurinSpacing.sm)

            if let outcome = lastBulkOutcome {
                DlqBulkOutcomeBanner(outcome: outcome) { lastBulkOutcome = nil }
                    .padding(.horizontal, BurinSpacing.md)
                    .padding(.top, BurinSpacing.sm)
            }

            Divider().padding(.top, BurinSpacing.sm)

            HSplitView {
                listColumn
                detailColumn
            }
        }
        .alert(item: $pendingBulkAction) { action in
            Alert(
                title: Text(action.title),
                message: Text(action.detail + "\n\(store.dlqMultiSelection.count) selected."),
                primaryButton: .destructive(Text(action.confirmationLabel)) {
                    Task { await runBulk(action) }
                },
                secondaryButton: .cancel()
            )
        }
    }

    private var visibleSelectedCount: Int {
        store.filteredDlqEntries.lazy.filter { store.dlqMultiSelection.contains($0.id) }.count
    }

    private var bindingForTrigger: Binding<String?> {
        Binding(
            get: { store.dlqFilterTrigger },
            set: { store.dlqFilterTrigger = $0 }
        )
    }

    private var bindingForProvider: Binding<String?> {
        Binding(
            get: { store.dlqFilterProvider },
            set: { store.dlqFilterProvider = $0 }
        )
    }

    private var bindingForErrorClass: Binding<String?> {
        Binding(
            get: { store.dlqFilterErrorClass },
            set: { store.dlqFilterErrorClass = $0 }
        )
    }

    private var bindingForTimeWindow: Binding<HarnDlqFilter.TimeWindow> {
        Binding(
            get: { store.dlqFilterTimeWindow },
            set: { store.dlqFilterTimeWindow = $0 }
        )
    }

    private func runBulk(_ action: BulkAction) async {
        let outcome: HarnDlqBulkOutcome
        switch action {
        case .replay:
            outcome = await store.replaySelectedDlqEntries()
        case .purge:
            outcome = await store.purgeSelectedDlqEntries()
        }
        lastBulkOutcome = outcome
    }

    @ViewBuilder
    private var listColumn: some View {
        let entries = store.filteredDlqEntries
        if entries.isEmpty {
            DlqEmptyState(isFiltered: store.dlqFilter.isActive)
                .frame(minWidth: 280)
        } else {
            DlqEntryList(
                entries: entries,
                selectedID: $store.selectedDlqEntryID,
                multiSelection: $store.dlqMultiSelection
            )
            .frame(minWidth: 280)
        }
    }

    @ViewBuilder
    private var detailColumn: some View {
        if let entry = store.selectedDlqEntry {
            DlqEntryDetailView(
                entry: entry,
                onReplay: { Task { await store.replay(entry: entry) } },
                onReplayDrift: { Task { await store.replayAcceptingDrift(entry: entry) } },
                onDrop: { Task { await store.discard(entry: entry) } },
                onExport: {
                    switch store.exportAsFixture(entry: entry) {
                    case .success:
                        exportFailureMessage = nil
                    case .failure(let error):
                        exportFailureMessage = error.localizedDescription
                    }
                },
                exportFailureMessage: exportFailureMessage,
                onClearExportError: { exportFailureMessage = nil }
            )
            .frame(minWidth: 360)
        } else {
            DlqDetailPlaceholder()
                .frame(minWidth: 360)
        }
    }
}

private struct DlqSummaryCard: View {
    let counts: [HarnDlqErrorClassCount]
    let total: Int

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            HStack(alignment: .firstTextBaseline) {
                Text("Failures by error class")
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                Spacer()
                Text("\(total) total")
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.secondary)
            }

            if counts.isEmpty {
                Text("No DLQ entries to summarize.")
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.secondary)
            } else {
                stackedBar(counts: counts, total: total)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 6)], alignment: .leading, spacing: 6) {
                    ForEach(counts) { count in
                        legendChip(count: count)
                    }
                }
            }
        }
        .padding(BurinSpacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BurinColors.surfaceSubtle)
        .clipShape(RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous))
    }

    private func stackedBar(counts: [HarnDlqErrorClassCount], total: Int) -> some View {
        GeometryReader { proxy in
            HStack(spacing: 1) {
                ForEach(counts) { count in
                    let width = proxy.size.width * (Double(count.count) / Double(max(total, 1)))
                    Rectangle()
                        .fill(DlqErrorClassPalette.color(for: count.errorClass))
                        .frame(width: max(width, 4))
                        .help("\(count.label): \(count.count)")
                }
            }
        }
        .frame(height: 14)
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    private func legendChip(count: HarnDlqErrorClassCount) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(DlqErrorClassPalette.color(for: count.errorClass))
                .frame(width: 8, height: 8)
            Text("\(count.label) \(count.count)")
                .font(.burin(BurinFontSize.micro))
                .lineLimit(1)
        }
    }
}

private struct DlqFilterBar: View {
    @Binding var trigger: String?
    @Binding var provider: String?
    @Binding var errorClass: String?
    @Binding var timeWindow: HarnDlqFilter.TimeWindow
    let triggers: [String]
    let providers: [String]
    let classes: [String]
    let isActive: Bool
    let onClear: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: BurinSpacing.sm) {
                filterMenu(
                    label: String(localized: "Trigger"),
                    selection: $trigger,
                    options: triggers,
                    title: { $0 }
                )
                filterMenu(
                    label: String(localized: "Provider"),
                    selection: $provider,
                    options: providers,
                    title: { $0 }
                )
                filterMenu(
                    label: String(localized: "Class"),
                    selection: $errorClass,
                    options: classes,
                    title: { HarnDlqErrorClassifier.displayLabel(for: $0) }
                )
                Picker("Time", selection: $timeWindow) {
                    ForEach(HarnDlqFilter.TimeWindow.allCases, id: \.self) { window in
                        Text(window.label).tag(window)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: 130)
                Spacer()
                if isActive {
                    Button("Clear", action: onClear)
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                }
            }
        }
    }

    private func filterMenu(
        label: String,
        selection: Binding<String?>,
        options: [String],
        title: @escaping (String) -> String
    ) -> some View {
        Menu {
            Button("All") { selection.wrappedValue = nil }
            Divider()
            ForEach(options, id: \.self) { option in
                Button(title(option)) { selection.wrappedValue = option }
            }
        } label: {
            HStack(spacing: 4) {
                Text(label)
                    .font(.burin(BurinFontSize.micro, weight: .semibold))
                    .foregroundColor(.secondary)
                Text(selection.wrappedValue.map(title) ?? "All")
                    .font(.burin(BurinFontSize.micro, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(BurinColors.surfaceSubtle)
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }
}

private struct DlqBulkActionBar: View {
    let selectedCount: Int
    let onReplay: () -> Void
    let onPurge: () -> Void
    let onClear: () -> Void

    var body: some View {
        HStack(spacing: BurinSpacing.sm) {
            Text(selectedCount == 0 ? "Select rows to enable bulk actions." : "\(selectedCount) selected")
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(.secondary)
            Spacer()
            Button("Replay all", action: onReplay)
                .buttonStyle(.burinPrimary)
                .controlSize(.small)
                .disabled(selectedCount == 0)
            Button("Purge all", role: .destructive, action: onPurge)
                .buttonStyle(.burinDestructive)
                .controlSize(.small)
                .disabled(selectedCount == 0)
            if selectedCount > 0 {
                Button("Clear", action: onClear)
                    .buttonStyle(.borderless)
                    .controlSize(.small)
            }
        }
    }
}

private struct DlqBulkOutcomeBanner: View {
    let outcome: HarnDlqBulkOutcome
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: BurinSpacing.sm) {
            Image(systemName: outcome.didFullySucceed ? "checkmark.circle" : "exclamationmark.triangle")
                .foregroundColor(outcome.didFullySucceed ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(headline)
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                if !outcome.failed.isEmpty {
                    ForEach(outcome.failed.prefix(3), id: \.id) { failure in
                        Text("\(failure.id): \(failure.error)")
                            .font(.burin(BurinFontSize.micro))
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                    if outcome.failed.count > 3 {
                        Text("+\(outcome.failed.count - 3) more failures")
                            .font(.burin(BurinFontSize.micro))
                            .foregroundColor(.secondary)
                    }
                }
            }
            Spacer()
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.burin(BurinFontSize.micro))
            }
            .buttonStyle(.plain)
        }
        .padding(BurinSpacing.sm)
        .background(BurinColors.surfaceSubtle)
        .clipShape(RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous))
    }

    private var headline: String {
        if outcome.didFullySucceed {
            return "Bulk action succeeded for \(outcome.succeeded) entries."
        }
        return "Bulk action partial: \(outcome.succeeded) succeeded, \(outcome.failureCount) failed."
    }
}

private struct DlqEntryList: View {
    let entries: [HarnDlqEntry]
    @Binding var selectedID: String?
    @Binding var multiSelection: Set<String>

    var body: some View {
        List(selection: $selectedID) {
            ForEach(entries) { entry in
                DlqEntryRowView(
                    entry: entry,
                    isInBulkSelection: multiSelection.contains(entry.id),
                    toggleBulk: {
                        if multiSelection.contains(entry.id) {
                            multiSelection.remove(entry.id)
                        } else {
                            multiSelection.insert(entry.id)
                        }
                    }
                )
                .tag(entry.id)
            }
        }
        .listStyle(.sidebar)
    }
}

struct DlqEntryRowView: View {
    let entry: HarnDlqEntry
    let isInBulkSelection: Bool
    let toggleBulk: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: BurinSpacing.sm) {
            Toggle("", isOn: Binding(
                get: { isInBulkSelection },
                set: { _ in toggleBulk() }
            ))
            .toggleStyle(.burinCheckbox)
            .labelsHidden()
            .accessibilityLabel(isInBulkSelection ? "Deselect \(entry.id)" : "Select \(entry.id)")

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(entry.triggerId)
                        .font(.burin(BurinFontSize.body, weight: .medium))
                        .lineLimit(1)
                    Spacer()
                    DlqErrorClassChip(errorClass: entry.errorClass)
                }
                Text("\(entry.attemptCount) attempts, \(entry.timestampText)")
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.secondary)
                Text(entry.error)
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

struct DlqErrorClassChip: View {
    let errorClass: String

    var body: some View {
        Text(HarnDlqErrorClassifier.displayLabel(for: errorClass))
            .font(.burin(BurinFontSize.micro, weight: .semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule(style: .continuous)
                    .fill(DlqErrorClassPalette.color(for: errorClass).opacity(0.18))
            )
            .foregroundColor(DlqErrorClassPalette.color(for: errorClass))
    }
}

enum DlqErrorClassPalette {
    static func color(for errorClass: String) -> Color {
        switch errorClass {
        case "provider_5xx": return BurinColors.danger
        case "handler_timeout": return BurinColors.warning
        case "handler_panic": return BurinColors.accent
        case "predicate_panic": return BurinColors.reasoning
        case "auth_failed": return BurinColors.info
        case "budget_exhausted": return BurinColors.success
        case "unknown": return Color.gray
        default: return Color.gray.opacity(0.7)
        }
    }
}

private struct DlqEmptyState: View {
    let isFiltered: Bool

    var body: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "tray")
                .font(.system(size: 26))
                .foregroundColor(.secondary)
            Text(isFiltered ? "No matching DLQ entries" : "No DLQ entries")
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
            Text(isFiltered
                 ? "Adjust the filters above to see more entries."
                 : "Dead-lettered events will appear here when retries are exhausted.")
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct DlqDetailPlaceholder: View {
    var body: some View {
        VStack {
            Spacer()
            Text("Select a DLQ entry")
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct DlqEntryDetailView: View {
    let entry: HarnDlqEntry
    let onReplay: () -> Void
    let onReplayDrift: () -> Void
    let onDrop: () -> Void
    let onExport: () -> Void
    let exportFailureMessage: String?
    let onClearExportError: () -> Void
    @State private var isShowingDriftConfirmation = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                header
                metricsBlock

                actionRow

                if let exportFailureMessage {
                    HStack(alignment: .top, spacing: BurinSpacing.sm) {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundColor(.orange)
                        Text(exportFailureMessage)
                            .font(.burin(BurinFontSize.micro))
                            .foregroundColor(.secondary)
                            .lineLimit(3)
                        Spacer()
                        Button(action: onClearExportError) {
                            Image(systemName: "xmark")
                                .font(.burin(BurinFontSize.micro))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(BurinSpacing.sm)
                    .background(BurinColors.surfaceSubtle)
                    .clipShape(RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous))
                }

                Text("Payload")
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                projectSidebarJSONBlock(entry.payloadPretty)

                Text("Attempt history")
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                if entry.retryHistory.isEmpty {
                    Text("No recorded retry attempts.")
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(entry.retryHistory) { attempt in
                            attemptRow(attempt)
                        }
                    }
                }

                Text("Full event")
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                projectSidebarJSONBlock(entry.eventPretty)
            }
            .padding()
        }
        .alert("Replay accepting drift?", isPresented: $isShowingDriftConfirmation) {
            Button("Replay") { onReplayDrift() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Inputs referenced by this event may have changed since it was first dispatched. Replaying anyway will run the handler against the current workspace state.")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: BurinSpacing.sm) {
                Text(entry.triggerId)
                    .font(.burin(BurinFontSize.headline, weight: .semibold))
                DlqErrorClassChip(errorClass: entry.errorClass)
            }
            Text("\(entry.provider), \(entry.kind)")
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)
        }
    }

    private var metricsBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            projectSidebarMetricBlock(label: "Event", value: entry.eventId)
            projectSidebarMetricBlock(label: "Timestamp", value: entry.timestampText)
            projectSidebarMetricBlock(label: "Attempts", value: "\(entry.attemptCount)")
            projectSidebarMetricBlock(label: "Last error", value: entry.error)
        }
    }

    private var actionRow: some View {
        HStack(spacing: BurinSpacing.sm) {
            Button("Replay event", action: onReplay)
                .buttonStyle(.burinPrimary)
                .controlSize(.small)
            Button("Replay accepting drift", action: { isShowingDriftConfirmation = true })
                .buttonStyle(.burinStandard)
                .controlSize(.small)
            Button("Export as fixture", action: onExport)
                .buttonStyle(.burinStandard)
                .controlSize(.small)
            Button("Drop from DLQ", role: .destructive, action: onDrop)
                .buttonStyle(.burinDestructive)
                .controlSize(.small)
        }
    }

    private func attemptRow(_ attempt: HarnDlqAttempt) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Attempt \(attempt.attempt), \(attempt.status)")
                .font(.burin(BurinFontSize.body, weight: .medium))
            Text(attempt.at)
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(.secondary)
            if let error = attempt.error {
                Text(error)
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(BurinColors.surfaceSubtle)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
