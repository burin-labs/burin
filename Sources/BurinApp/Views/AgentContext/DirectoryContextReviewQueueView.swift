//
//  DirectoryContextReviewQueueView.swift
//  burin
//
//  Review queue for code-anchored directory-context drift.
//

import AppKit
import SwiftUI
import BurinCore

private enum DirectoryReviewDisposition: String {
    case accepted
    case rejected

    var displayLabel: String {
        switch self {
        case .accepted: return String(localized: "Accepted")
        case .rejected: return String(localized: "Rejected")
        }
    }
}

struct DirectoryContextReviewQueueView: View {
    let projectRoot: String
    @Binding var statusMessage: String?

    @State private var inventory: ContextDigestDriftInventory = .empty
    @State private var reviewState = DirectoryContextReviewState()
    @State private var selectedRecordID: String?
    @State private var searchText = ""

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                filterBar
                Divider()
                recordList
            }
            .frame(minWidth: 340, idealWidth: 390)

            detailPane
        }
        .onAppear(perform: reload)
    }

    private var filterBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search directory context", text: $searchText)
                    .textFieldStyle(.burin)
                Button("Reload", action: reload)
            }
            HStack(spacing: 8) {
                metric("\(inventory.driftCount)", String(localized: "drift"))
                metric("\(pendingRecords.count)", String(localized: "pending"))
                metric("\(inventory.staleCount)", String(localized: "stale"))
                metric("\(inventory.unverifiedCount)", String(localized: "unverified"))
                metric("\(affectedTokenCount(pendingRecords))", String(localized: "tokens"))
                Spacer()
            }
        }
        .padding(8)
    }

    private var recordList: some View {
        List(selection: $selectedRecordID) {
            Section("Review Queue") {
                if filteredPending.isEmpty {
                    emptyRow(String(localized: "No directory context drift"))
                } else {
                    ForEach(filteredPending) { record in
                        recordRow(record)
                            .tag(record.id as String?)
                    }
                }
            }
            Section("Reviewed") {
                if filteredReviewed.isEmpty {
                    emptyRow(String(localized: "No reviewed drift records"))
                } else {
                    ForEach(filteredReviewed) { record in
                        recordRow(record)
                            .tag(record.id as String?)
                    }
                }
            }
        }
    }

    private var detailPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let record = selectedRecord {
                detailHeader(record)
                driftDetail(record)
                hashPanel(record)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No directory context selected")
                        .font(.burin(BurinFontSize.title, weight: .semibold))
                    Text("Directory context drift records appear here.")
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                }
                Spacer()
            }
        }
        .padding()
        .frame(minWidth: 580)
    }

    private func detailHeader(_ record: ContextDigestClaimDriftRecord) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    statusBadge(
                        record.state.capitalized,
                        tint: record.state == "stale" ? .orange : .secondary
                    )
                    let review = reviewState.record(for: record.id)
                    if review.disposition != "pending" {
                        statusBadge(
                            DirectoryReviewDisposition(rawValue: review.disposition)?.displayLabel ?? review.disposition,
                            tint: review.disposition == "accepted" ? .green : .red
                        )
                    }
                    if review.optedOut {
                        statusBadge(String(localized: "Opted out"), tint: .gray)
                    }
                }
                Text(record.id)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
            actionButtons(record)
        }
    }

    private func actionButtons(_ record: ContextDigestClaimDriftRecord) -> some View {
        let review = reviewState.record(for: record.id)
        return HStack(spacing: 8) {
            Button("Accept") { mark(record, disposition: .accepted) }
            Button("Reject", role: .destructive) { mark(record, disposition: .rejected) }
            Button(review.optedOut ? String(localized: "Opt In") : String(localized: "Opt Out")) {
                setOptedOut(record, optedOut: !review.optedOut)
            }
            Button("Open") { open(record) }
            Button("Copy Path") { copyPath(record) }
        }
    }

    private func driftDetail(_ record: ContextDigestClaimDriftRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(record.artifactTitle)
                .font(.burin(BurinFontSize.body, weight: .semibold))
            HStack(spacing: 8) {
                metadataPill(record.directory, tint: .secondary)
                metadataPill(String(localized: "\(record.tokenCount) tokens"), tint: .secondary)
                metadataPill(record.artifactFile, tint: .secondary)
                Spacer()
            }
            Text(record.reason)
                .font(.burin(BurinFontSize.body))
                .textSelection(.enabled)
            Text(record.relativePath)
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.secondary)
                .textSelection(.enabled)
        }
        .padding(10)
        .background(BurinColors.sectionBackground)
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func hashPanel(_ record: ContextDigestClaimDriftRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Code Anchors")
                .font(.burin(BurinFontSize.label, weight: .semibold))
            hashRow(String(localized: "Stored structure"), value: record.storedStructureHash)
            hashRow(String(localized: "Current structure"), value: record.currentStructureHash)
            hashRow(String(localized: "Stored content"), value: record.storedContentHash)
            hashRow(String(localized: "Current content"), value: record.currentContentHash)
        }
        .padding(10)
        .background(BurinColors.sectionBackground)
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func hashRow(_ label: String, value: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.burin(BurinFontSize.label, weight: .medium))
                .frame(width: 116, alignment: .leading)
            Text(value ?? String(localized: "(missing)"))
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(value == nil ? .orange : .secondary)
                .lineLimit(1)
                .textSelection(.enabled)
        }
    }

    private func recordRow(_ record: ContextDigestClaimDriftRecord) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(record.artifactTitle)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .lineLimit(1)
                Spacer()
                Text(record.state)
                    .font(.burin(BurinFontSize.label, weight: .semibold))
                    .foregroundColor(record.state == "stale" ? .orange : .secondary)
            }
            Text(record.reason)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
                .lineLimit(2)
            HStack(spacing: 6) {
                metadataPill(record.directory, tint: .secondary)
                metadataPill(String(localized: "\(record.tokenCount) tokens"), tint: .secondary)
                let review = reviewState.record(for: record.id)
                if review.disposition != "pending" {
                    statusBadge(
                        DirectoryReviewDisposition(rawValue: review.disposition)?.displayLabel ?? review.disposition,
                        tint: review.disposition == "accepted" ? .green : .red
                    )
                }
                if review.optedOut {
                    statusBadge(String(localized: "Opted out"), tint: .gray)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.label))
            .foregroundColor(.secondary)
    }

    private func metric(_ value: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(value)
                .font(.burin(BurinFontSize.label, weight: .semibold))
            Text(label)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
        }
    }

    private func statusBadge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.label))
            .foregroundColor(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.85))
            .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func metadataPill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.label))
            .foregroundColor(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12))
            .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private var pendingRecords: [ContextDigestClaimDriftRecord] {
        inventory.records.filter { record in
            let review = reviewState.record(for: record.id)
            return review.disposition == "pending" && !review.optedOut
        }
    }

    private var reviewedRecords: [ContextDigestClaimDriftRecord] {
        inventory.records.filter { record in
            let review = reviewState.record(for: record.id)
            return review.disposition != "pending" || review.optedOut
        }
    }

    private var filteredPending: [ContextDigestClaimDriftRecord] {
        filtered(pendingRecords)
    }

    private var filteredReviewed: [ContextDigestClaimDriftRecord] {
        filtered(reviewedRecords)
    }

    private var selectedRecord: ContextDigestClaimDriftRecord? {
        guard let selectedRecordID else { return nil }
        return inventory.records.first { $0.id == selectedRecordID }
    }

    private func filtered(_ records: [ContextDigestClaimDriftRecord]) -> [ContextDigestClaimDriftRecord] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return records }
        return records.filter { record in
            [
                record.artifactID,
                record.artifactFile,
                record.artifactTitle,
                record.directory,
                record.reason,
                record.state,
                record.relativePath
            ]
            .joined(separator: " ")
            .lowercased()
            .contains(query)
        }
    }

    private func affectedTokenCount(_ records: [ContextDigestClaimDriftRecord]) -> Int {
        var seen: Set<String> = []
        return records.reduce(0) { total, record in
            guard seen.insert(record.artifactFile).inserted else {
                return total
            }
            return total + record.tokenCount
        }
    }

    private func reload() {
        let store = DirectoryMetadataStore.load(from: projectRoot) ?? DirectoryMetadataStore()
        inventory = ContextDigestDriftInventory.capture(projectRoot: projectRoot, metadataStore: store)
        reviewState = reviewStore.load()
        if selectedRecordID == nil || selectedRecord == nil {
            selectedRecordID = inventory.records.first?.id
        }
        statusMessage = String(localized: "Loaded directory-context drift records: \(inventory.driftCount).")
    }

    private func mark(
        _ record: ContextDigestClaimDriftRecord,
        disposition: DirectoryReviewDisposition
    ) {
        do {
            reviewState = try reviewStore.mark(id: record.id, disposition: disposition.rawValue)
            switch disposition {
            case .accepted: statusMessage = String(localized: "Accepted \(record.artifactID).")
            case .rejected: statusMessage = String(localized: "Rejected \(record.artifactID).")
            }
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    private func setOptedOut(
        _ record: ContextDigestClaimDriftRecord,
        optedOut: Bool
    ) {
        do {
            reviewState = try reviewStore.setOptedOut(id: record.id, optedOut: optedOut)
            statusMessage = optedOut
                ? String(localized: "\(record.artifactID) opted out.")
                : String(localized: "\(record.artifactID) opted in.")
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    private func open(_ record: ContextDigestClaimDriftRecord) {
        NSWorkspace.shared.open(URL(fileURLWithPath: absolutePath(record)))
    }

    private func copyPath(_ record: ContextDigestClaimDriftRecord) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(absolutePath(record), forType: .string)
        statusMessage = String(localized: "Copied \(record.relativePath).")
    }

    private func absolutePath(_ record: ContextDigestClaimDriftRecord) -> String {
        (projectRoot as NSString).appendingPathComponent(record.relativePath)
    }

    private var reviewStore: DirectoryContextReviewStore {
        DirectoryContextReviewStore(projectRoot: projectRoot)
    }
}
