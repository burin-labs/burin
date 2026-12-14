import SwiftUI

struct TrustGraphSidebarView: View {
    @ObservedObject var store: HarnOrchestratorSidebarStore
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var expandedTraceIDs: Set<String> = []
    @State private var knownTraceIDs: Set<String> = []
    @State private var selectedTiers: Set<TrustRecordSummary.AutonomyTier> = []
    @State private var selectedOutcomes: Set<TrustRecordSummary.Outcome> = []

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            listColumn
        } detail: {
            detailColumn
        }
        .navigationSplitViewStyle(.balanced)
        .onAppear {
            syncExpandedTraceState()
            normalizeSelection()
        }
        .onChange(of: groupedRecords.map(\.id)) { _, _ in
            syncExpandedTraceState()
            normalizeSelection()
        }
        .onChange(of: selectedTiers) { _, _ in
            normalizeSelection()
        }
        .onChange(of: selectedOutcomes) { _, _ in
            normalizeSelection()
        }
    }

    private var listColumn: some View {
        VStack(spacing: 0) {
            filterChips

            if groupedRecords.isEmpty {
                emptyState(
                    title: String(localized: "No trust records"),
                    message: String(localized: "Agents will populate this timeline as they make autonomy decisions.")
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: BurinSpacing.sm) {
                        ForEach(groupedRecords) { group in
                            DisclosureGroup(
                                isExpanded: binding(for: group.id),
                                content: {
                                    VStack(alignment: .leading, spacing: BurinSpacing.xs) {
                                        ForEach(group.records) { record in
                                            Button {
                                                store.selectedTrustRecordID = record.id
                                            } label: {
                                                TrustRecordRow(
                                                    record: record,
                                                    isSelected: store.selectedTrustRecordID == record.id
                                                )
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                    .padding(.top, BurinSpacing.xs)
                                },
                                label: {
                                    TrustTraceHeader(group: group)
                                }
                            )
                            .padding(.horizontal, BurinSpacing.md)
                            .padding(.vertical, BurinSpacing.xs)
                            .background(BurinColors.surfaceTint)
                            .continuousCornerRadius(BurinCornerRadius.lg)
                        }
                    }
                    .padding(BurinSpacing.md)
                }
            }
        }
    }

    @ViewBuilder
    private var detailColumn: some View {
        if let record = selectedRecord {
            TrustRecordDetail(record: record)
        } else {
            placeholder(text: String(localized: "Select a trust record"))
        }
    }

    private var selectedRecord: TrustRecordSummary? {
        guard let selectedTrustRecordID = store.selectedTrustRecordID else { return nil }
        return filteredRecords.first(where: { $0.id == selectedTrustRecordID })
    }

    private var filteredRecords: [TrustRecordSummary] {
        store.trustRecords.filter {
            $0.matches(selectedTiers: selectedTiers, selectedOutcomes: selectedOutcomes)
        }
    }

    private var groupedRecords: [TrustTraceGroup] {
        let grouped = Dictionary(grouping: filteredRecords, by: \.traceID)
        return grouped.values
            .map(TrustTraceGroup.init(records:))
            .sorted { lhs, rhs in
                switch compareDates(lhs.earliestTimestamp, rhs.earliestTimestamp) {
                case .orderedAscending:
                    return true
                case .orderedDescending:
                    return false
                case .orderedSame:
                    return lhs.id < rhs.id
                }
            }
    }

    private var filterChips: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.xs) {
            FilterChipStrip(
                title: String(localized: "Tier"),
                values: TrustRecordSummary.AutonomyTier.allCases,
                selection: $selectedTiers,
                tint: tierTint,
                label: \.label
            )
            FilterChipStrip(
                title: String(localized: "Outcome"),
                values: TrustRecordSummary.Outcome.allCases,
                selection: $selectedOutcomes,
                tint: outcomeTint,
                label: \.label
            )
        }
        .padding(.horizontal, BurinSpacing.md)
        .padding(.vertical, BurinSpacing.sm)
        .borderBottom()
    }

    private func binding(for traceID: String) -> Binding<Bool> {
        Binding(
            get: { expandedTraceIDs.contains(traceID) },
            set: { isExpanded in
                if isExpanded {
                    expandedTraceIDs.insert(traceID)
                } else {
                    expandedTraceIDs.remove(traceID)
                }
            }
        )
    }

    private func syncExpandedTraceState() {
        let traceIDs = Set(groupedRecords.map(\.id))
        let newTraceIDs = traceIDs.subtracting(knownTraceIDs)
        expandedTraceIDs.formUnion(newTraceIDs)
        expandedTraceIDs = expandedTraceIDs.intersection(traceIDs)
        knownTraceIDs = traceIDs
    }

    private func normalizeSelection() {
        guard !filteredRecords.isEmpty else {
            store.selectedTrustRecordID = nil
            return
        }
        if let selectedTrustRecordID = store.selectedTrustRecordID,
           filteredRecords.contains(where: { $0.id == selectedTrustRecordID }) {
            return
        }
        store.selectedTrustRecordID = filteredRecords.first?.id
    }

    private func compareDates(_ lhs: Date?, _ rhs: Date?) -> ComparisonResult {
        switch (lhs, rhs) {
        case let (lhs?, rhs?):
            if lhs < rhs {
                return .orderedAscending
            }
            if lhs > rhs {
                return .orderedDescending
            }
            return .orderedSame
        case (_?, nil):
            return .orderedAscending
        case (nil, _?):
            return .orderedDescending
        case (nil, nil):
            return .orderedSame
        }
    }

    private func tierTint(_ tier: TrustRecordSummary.AutonomyTier) -> Color {
        switch tier {
        case .shadow:
            return .gray
        case .suggest:
            return BurinColors.info
        case .actWithApproval:
            return .orange
        case .actAuto:
            return BurinColors.accent
        }
    }

    private func outcomeTint(_ outcome: TrustRecordSummary.Outcome) -> Color {
        switch outcome {
        case .success:
            return .green
        case .failure:
            return .red
        case .denied:
            return .orange
        case .timeout:
            return .gray
        }
    }

    private func emptyState(title: String, message: String) -> some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "tray")
                .font(.system(size: 26))
                .foregroundColor(.secondary)
            Text(title)
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
            Text(message)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func placeholder(text: String) -> some View {
        VStack {
            Spacer()
            Text(text)
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(.secondary)
            Spacer()
        }
    }
}

private struct TrustTraceGroup: Identifiable {
    let traceID: String
    let records: [TrustRecordSummary]

    init(records: [TrustRecordSummary]) {
        self.records = TrustRecordSummary.sortChronologically(records)
        self.traceID = records.first?.traceID ?? UUID().uuidString
    }

    var id: String { traceID }
    var earliestRecord: TrustRecordSummary? { records.first }
    var earliestTimestamp: Date? { earliestRecord?.timestampDate }
    var earliestTimestampText: String { earliestRecord?.timestampText ?? "Unknown time" }
    var agent: String { earliestRecord?.agent ?? "Unknown agent" }
    var recordCount: Int { records.count }
}

private struct TrustTraceHeader: View {
    let group: TrustTraceGroup

    var body: some View {
        HStack(alignment: .top, spacing: BurinSpacing.sm) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: BurinSpacing.xs) {
                    Text(group.agent)
                        .font(.burin(BurinFontSize.body, weight: .medium))
                        .lineLimit(1)
                    Text("\(group.recordCount)")
                        .font(.burin(BurinFontSize.micro, weight: .semibold))
                        .foregroundColor(.secondary)
                }
                Text(group.earliestTimestampText)
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.secondary)
                Text(group.traceID)
                    .font(.burin(BurinFontSize.micro, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Text("Records: \(group.recordCount)")
                .font(AgentTypography.font(10, weight: .medium, minimum: 9))
                .foregroundColor(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(BurinColors.surfaceSubtle)
                .continuousCornerRadius(BurinCornerRadius.sm)
        }
    }
}

private struct TrustRecordRow: View {
    let record: TrustRecordSummary
    let isSelected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.xs) {
            HStack(spacing: BurinSpacing.xs) {
                Text(record.timestampText)
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.secondary)
                Spacer()
                Text(record.agent)
                    .font(.burin(BurinFontSize.micro, weight: .semibold))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Text(record.action)
                .font(.burin(BurinFontSize.body, weight: .medium))
                .lineLimit(2)
            HStack(spacing: 6) {
                TrustBadge(text: record.outcome.label, tint: outcomeTint)
                TrustBadge(text: record.autonomyTier.label, tint: tierTint)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, BurinSpacing.sm)
        .padding(.vertical, BurinSpacing.sm)
        .background(isSelected ? BurinColors.accentWash : Color.clear)
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                .stroke(isSelected ? BurinColors.accent.opacity(0.35) : Color.clear, lineWidth: 1)
        )
        .continuousCornerRadius(BurinCornerRadius.md)
    }

    private var outcomeTint: Color {
        switch record.outcome {
        case .success:
            return .green
        case .failure:
            return .red
        case .denied:
            return .orange
        case .timeout:
            return .gray
        }
    }

    private var tierTint: Color {
        switch record.autonomyTier {
        case .shadow:
            return .gray
        case .suggest:
            return BurinColors.info
        case .actWithApproval:
            return .orange
        case .actAuto:
            return BurinColors.accent
        }
    }
}

private struct TrustBadge: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(AgentTypography.font(10, weight: .medium, minimum: 9))
            .foregroundColor(tint.opacity(0.95))
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(tint.opacity(0.10))
            .continuousCornerRadius(BurinCornerRadius.sm)
    }
}

private struct FilterChipStrip<Value: Hashable & Identifiable>: View {
    let title: String
    let values: [Value]
    @Binding var selection: Set<Value>
    let tint: (Value) -> Color
    let label: KeyPath<Value, String>

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.burin(BurinFontSize.micro, weight: .semibold))
                .foregroundColor(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(values) { value in
                        let isSelected = selection.contains(value)
                        Button {
                            if isSelected {
                                selection.remove(value)
                            } else {
                                selection.insert(value)
                            }
                        } label: {
                            Text(value[keyPath: label])
                                .font(AgentTypography.font(11, weight: .medium, minimum: 10))
                                .foregroundColor(isSelected ? tint(value).opacity(0.95) : .primary.opacity(0.85))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(tint(value).opacity(isSelected ? 0.16 : 0.07))
                                .continuousCornerRadius(BurinCornerRadius.sm)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}

private struct TrustRecordDetail: View {
    let record: TrustRecordSummary

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                titleBlock(title: record.action, subtitle: "\(record.agent), \(record.outcome.label)")

                metricBlock(label: String(localized: "Timestamp"), value: record.timestampText)
                metricBlock(label: String(localized: "Trace ID"), value: record.traceID)
                metricBlock(label: String(localized: "Autonomy tier"), value: record.autonomyTier.label)
                metricBlock(label: String(localized: "Outcome"), value: record.outcome.label)
                metricBlock(label: String(localized: "Approver"), value: record.approver ?? "-")
                metricBlock(label: String(localized: "Cost"), value: record.costUSD.map { String(format: "$%.4f", $0) } ?? "-")

                Text("Raw record")
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                jsonBlock(record.rawJSON)
            }
            .padding()
        }
    }
}

@MainActor
@ViewBuilder
private func titleBlock(title: String, subtitle: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
        Text(title)
            .font(.burin(BurinFontSize.headline, weight: .semibold))
        Text(subtitle)
            .font(.burin(BurinFontSize.body))
            .foregroundColor(.secondary)
    }
}

@MainActor
@ViewBuilder
private func metricBlock(label: String, value: String) -> some View {
    VStack(alignment: .leading, spacing: 2) {
        Text(label)
            .font(.burin(BurinFontSize.micro, weight: .semibold))
            .foregroundColor(.secondary)
        Text(value)
            .font(.burin(BurinFontSize.body))
            .textSelection(.enabled)
    }
}

@MainActor
@ViewBuilder
private func jsonBlock(_ text: String) -> some View {
    ScrollView(.horizontal) {
        Text(text)
            .font(.burin(BurinFontSize.body, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            .padding(10)
            .background(BurinColors.surfaceSubtle)
            .continuousCornerRadius(BurinCornerRadius.lg)
    }
}
