//
//  HumanHypothesesInboxView.swift
//  burin
//

import SwiftUI
import BurinCore

struct HumanHypothesesInboxView: View {
    let projectRoot: String
    @Binding var statusMessage: String?

    @State private var records: [HumanHypothesisRecord] = []
    @State private var selectedID: String?
    @State private var statusFilter: HypothesisStatusFilter = .active
    @State private var title = ""
    @State private var rawNote = ""
    @State private var evidenceSummary = ""

    private let store = HumanHypothesisStore()

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                filterBar
                Divider()
                List(selection: $selectedID) {
                    ForEach(filteredRecords) { record in
                        row(record)
                            .tag(record.id as String?)
                    }
                }
            }
            .frame(minWidth: 360, idealWidth: 400)
            .onChange(of: selectedID) { _, _ in loadSelected() }

            editorPane
        }
        .task { await reload() }
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            Picker("", selection: $statusFilter) {
                ForEach(HypothesisStatusFilter.allCases, id: \.self) { filter in
                    Text(filterLabel(filter)).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
        .padding(8)
    }

    private var editorPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let selected {
                HStack(spacing: 8) {
                    statusBadge(selected.status)
                    if isExpired(selected) {
                        Text("Expired")
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(.orange)
                    }
                    Text("\(selected.scopeKind.displayName): \(selected.scopeValue)")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                    Spacer()
                }

                TextField("Title", text: $title)
                TextEditor(text: $rawNote)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 180)
                    .scrollContentBackground(.hidden)
                    .background(BurinColors.sectionBackground)
                    .continuousCornerRadius(BurinCornerRadius.sm)

                metadataGrid(selected)

                TextEditor(text: $evidenceSummary)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 72)
                    .scrollContentBackground(.hidden)
                    .background(BurinColors.sectionBackground)
                    .continuousCornerRadius(BurinCornerRadius.sm)

                HStack {
                    Button("Save", action: saveSelected)
                    Button("Verifying") { setStatus(.verifying) }
                    Button("Confirmed") { setStatus(.confirmed, outcome: .confirmed) }
                    Button("Disproven", role: .destructive) { setStatus(.disproven, outcome: .disproven) }
                    Button("Stale") { setStatus(.stale) }
                    Button("Archive") { setStatus(.archived) }
                    Spacer()
                    Button("Delete", role: .destructive, action: deleteSelected)
                }

                if !selected.evidence.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Evidence")
                            .font(.burin(BurinFontSize.label, weight: .semibold))
                        ForEach(selected.evidence) { evidence in
                            Text("\(evidence.outcome.rawValue): \(evidence.summary)")
                                .font(.burin(BurinFontSize.label))
                                .foregroundColor(.secondary)
                        }
                    }
                }
            } else {
                ContentUnavailableView("No hypothesis selected", systemImage: "lightbulb")
            }
        }
        .padding()
        .frame(minWidth: 560)
    }

    private func row(_ record: HumanHypothesisRecord) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                statusBadge(record.status)
                Text(record.scopeKind.displayName)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                Spacer()
                Text(record.confidence.rawValue)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            }
            Text(record.title)
                .font(.burin(BurinFontSize.body, weight: .medium))
                .lineLimit(2)
            Text(record.rawNote)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
                .lineLimit(2)
        }
        .padding(.vertical, 4)
    }

    private func statusBadge(_ status: HumanHypothesisStatus) -> some View {
        Text(status.displayLabel)
            .font(.burin(BurinFontSize.label))
            .foregroundColor(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(status.color.opacity(0.85))
            .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func metadataGrid(_ record: HumanHypothesisRecord) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
            GridRow {
                Text("Author")
                Text(record.author)
            }
            GridRow {
                Text("Privacy")
                Text(record.privacyClassification.rawValue)
            }
            GridRow {
                Text("Tools")
                Text(record.suggestedTools.joined(separator: ", "))
            }
            GridRow {
                Text("Verification")
                Text(record.suggestedVerificationSteps.joined(separator: "; "))
            }
            GridRow {
                Text("Checkback")
                Text(formatDate(record.checkbackAt))
            }
            GridRow {
                Text("Expires")
                Text(formatDate(record.expiresAt))
            }
        }
        .font(.burin(BurinFontSize.label))
        .foregroundColor(.secondary)
    }

    private var filteredRecords: [HumanHypothesisRecord] {
        switch statusFilter {
        case .all:
            return records
        case .active:
            return records.filter { ($0.status == .active || $0.status == .verifying) && !isExpired($0) }
        case .confirmed:
            return records.filter { $0.status == .confirmed }
        case .disproven:
            return records.filter { $0.status == .disproven }
        case .stale:
            return records.filter { $0.status == .stale || isExpired($0) }
        case .archived:
            return records.filter { $0.status == .archived }
        }
    }

    private var selected: HumanHypothesisRecord? {
        records.first { $0.id == selectedID }
    }

    private func filterLabel(_ filter: HypothesisStatusFilter) -> String {
        switch filter {
        case .all: return String(localized: "All (\(records.count))")
        case .active:
            return String(localized: "Active (\(records.filter { ($0.status == .active || $0.status == .verifying) && !isExpired($0) }.count))")
        case .confirmed: return String(localized: "Confirmed (\(records.filter { $0.status == .confirmed }.count))")
        case .disproven: return String(localized: "Disproven (\(records.filter { $0.status == .disproven }.count))")
        case .stale: return String(localized: "Stale (\(records.filter { $0.status == .stale || isExpired($0) }.count))")
        case .archived: return String(localized: "Archived (\(records.filter { $0.status == .archived }.count))")
        }
    }

    private func reload() async {
        let registry = await LibrarianRegistryBuilder.makeAppRegistry()
        records = await registry.query(
            LibrarianQuery(lane: .hypotheses, projectRoot: projectRoot)
        ).compactMap { record -> HumanHypothesisRecord? in
            if case let .hypothesis(value) = record { return value }
            return nil
        }
        if selectedID == nil {
            selectedID = filteredRecords.first?.id
            loadSelected()
        }
        statusMessage = String(localized: "Loaded hypotheses.")
    }

    private func loadSelected() {
        guard let selected else {
            title = ""
            rawNote = ""
            evidenceSummary = ""
            return
        }
        title = selected.title
        rawNote = selected.rawNote
        evidenceSummary = ""
    }

    private func saveSelected() {
        guard var selected else { return }
        do {
            let normalizedNote = HumanHypothesisDraft.normalizeText(rawNote)
            guard !normalizedNote.isEmpty else {
                statusMessage = String(localized: "Add a hypothesis note before saving.")
                return
            }
            let normalizedTitle = HumanHypothesisDraft.normalizeText(title)
            selected.title = normalizedTitle.isEmpty
                ? String(normalizedNote.prefix(80)).trimmingCharacters(in: .whitespacesAndNewlines)
                : normalizedTitle
            selected.rawNote = normalizedNote
            selected.updatedAt = Date()
            try store.save(selected, workspaceRoot: projectRoot)
            Task { await reload() }
            statusMessage = String(localized: "Saved hypothesis.")
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    private func setStatus(_ status: HumanHypothesisStatus, outcome: HumanHypothesisOutcome? = nil) {
        guard let selected else { return }
        do {
            let trimmedEvidence = evidenceSummary.trimmingCharacters(in: .whitespacesAndNewlines)
            let evidence = outcome.flatMap { outcome -> HumanHypothesisEvidence? in
                guard !trimmedEvidence.isEmpty else { return nil }
                return HumanHypothesisEvidence(outcome: outcome, summary: trimmedEvidence)
            }
            _ = try store.setStatus(
                id: selected.id,
                status: status,
                workspaceRoot: projectRoot,
                evidence: evidence
            )
            Task { await reload() }
            statusMessage = String(localized: "Hypothesis status: \(status.displayLabel).")
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    private func deleteSelected() {
        guard let selected else { return }
        do {
            try store.delete(id: selected.id, workspaceRoot: projectRoot)
            selectedID = nil
            Task { await reload() }
            statusMessage = String(localized: "Deleted hypothesis.")
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    private func isExpired(_ record: HumanHypothesisRecord, now: Date = Date()) -> Bool {
        guard let expiresAt = record.expiresAt else { return false }
        return expiresAt <= now
    }

    private func formatDate(_ date: Date?) -> String {
        guard let date else { return String(localized: "Not set") }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

enum HypothesisStatusFilter: CaseIterable {
    case all
    case active
    case confirmed
    case disproven
    case stale
    case archived
}

private extension HumanHypothesisStatus {
    var color: Color {
        switch self {
        case .active: return BurinColors.info
        case .verifying: return BurinColors.reasoning
        case .confirmed: return .green
        case .disproven: return .red
        case .stale: return .orange
        case .archived: return .gray
        }
    }
}
