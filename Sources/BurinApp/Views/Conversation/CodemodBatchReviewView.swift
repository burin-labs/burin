//
//  CodemodBatchReviewView.swift
//  burin
//

import SwiftUI
import LSPClient

struct CodemodBatchReviewView: View {
    let preview: CodemodBatchPreview
    let projectRoot: String

    @State private var selectedIDs: Set<String> = []
    @State private var expandedIDs: Set<String> = []
    @State private var appliedIDs: Set<String> = []
    @State private var failedIDs: Set<String> = []
    @State private var failureMessages: [String: String] = [:]
    @State private var statusText: String?
    @State private var pendingApply: PendingApplyRequest?

    private var groupedChanges: [CodemodChangeGroup] {
        let groups = Dictionary(grouping: preview.changes) { change in
            CodemodChangeGroupKey(ruleID: change.ruleID, path: change.path)
        }
        return groups.map { pair in
            CodemodChangeGroup(
                ruleID: pair.key.ruleID,
                path: pair.key.path,
                changes: pair.value.sorted { $0.safety.sortIndex < $1.safety.sortIndex }
            )
        }
        .sorted {
            if $0.ruleID != $1.ruleID { return $0.ruleID < $1.ruleID }
            return $0.path < $1.path
        }
    }

    private var selectedApplicableChanges: [CodemodPreviewChange] {
        preview.reviewableChanges.filter { selectedIDs.contains($0.id) && !appliedIDs.contains($0.id) }
    }

    private var safePendingChanges: [CodemodPreviewChange] {
        preview.safeChanges.filter { !appliedIDs.contains($0.id) }
    }

    private var shouldShowPreviewMessage: Bool {
        !preview.message.isEmpty && preview.status != "dry_run"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            safetySummary
            if shouldShowPreviewMessage {
                previewMessageRow
            }
            actionBar
            if let statusText {
                statusRow(statusText)
            }
            errorRows
            changeList
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.55))
        .continuousCornerRadius(BurinCornerRadius.sm)
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
                .stroke(Color.secondary.opacity(0.12), lineWidth: 1)
        )
        .onAppear {
            guard selectedIDs.isEmpty else { return }
            appliedIDs.formUnion(preview.changes.filter(\.applied).map(\.id))
            selectedIDs = Set(preview.safeChanges.filter { !appliedIDs.contains($0.id) }.map(\.id))
            if let first = preview.changes.first {
                expandedIDs.insert(first.id)
            }
        }
        .confirmationDialog(
            pendingApply?.title ?? "Apply codemod changes",
            isPresented: Binding(
                get: { pendingApply != nil },
                set: { if !$0 { pendingApply = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let request = pendingApply {
                Button(request.confirmLabel) {
                    apply(request.changes)
                    pendingApply = nil
                }
            }
            Button("Cancel", role: .cancel) {
                pendingApply = nil
            }
        } message: {
            if let request = pendingApply {
                Text(request.message)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "checklist.checked")
                .font(AgentTypography.font(11, minimum: 10))
                .foregroundColor(.orange)
            Text("Codemod preview")
                .font(AgentTypography.font(11, weight: .semibold, minimum: 10))
                .foregroundColor(.primary)
            Text("Changes: \(preview.changes.count)")
                .font(AgentTypography.font(10, minimum: 9))
                .foregroundColor(.secondary)
            if !preview.previewID.isEmpty {
                Text(preview.previewID)
                    .font(AgentTypography.font(9, minimum: 8).monospaced())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
        }
        .accessibilityElement(children: .combine)
    }

    private var safetySummary: some View {
        HStack(spacing: 5) {
            ForEach(HarnDiagnosticSafety.allCases, id: \.self) { safety in
                if let count = preview.safetyBuckets[safety], count > 0 {
                    HStack(spacing: 3) {
                        HarnSafetyChip(safety: safety)
                        Text("\(count)")
                            .font(AgentTypography.font(9, minimum: 8).monospaced())
                            .foregroundColor(.secondary)
                    }
                }
            }
            Spacer()
        }
    }

    private var previewMessageRow: some View {
        HStack(spacing: 5) {
            Image(systemName: preview.status == "blocked" ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .foregroundColor(preview.status == "blocked" ? .orange : .secondary)
            Text(preview.message)
                .font(AgentTypography.font(10, minimum: 9))
                .foregroundColor(.secondary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var actionBar: some View {
        HStack(spacing: 6) {
            Button {
                requestApply(safePendingChanges, title: "Apply all safe changes")
            } label: {
                Label("Apply all safe", systemImage: "checkmark.shield.fill")
                    .font(AgentTypography.font(10, weight: .medium, minimum: 9))
            }
            .buttonStyle(.burinPrimary)
            .disabled(safePendingChanges.isEmpty)

            Button {
                requestApply(selectedApplicableChanges, title: "Apply selected changes")
            } label: {
                Label("Apply selected", systemImage: "checkmark.circle")
                    .font(AgentTypography.font(10, weight: .medium, minimum: 9))
            }
            .buttonStyle(.burinStandard)
            .disabled(selectedApplicableChanges.isEmpty)

            Spacer()

            if preview.needsHumanChanges.isEmpty == false {
                Label("\(preview.needsHumanChanges.count) review required", systemImage: "person.fill.questionmark")
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder
    private var errorRows: some View {
        ForEach(preview.errors) { error in
            HStack(spacing: 5) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                Text("\(error.ruleID): \(error.message)")
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
        }
    }

    private var changeList: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(groupedChanges) { group in
                changeGroup(group)
            }
        }
    }

    private func changeGroup(_ group: CodemodChangeGroup) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: FileIcons.icon(for: group.fileName))
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(FileIcons.color(for: group.fileName))
                    .frame(width: 14)
                Text(group.fileName)
                    .font(AgentTypography.font(10, weight: .medium, minimum: 9))
                    .lineLimit(1)
                Text(group.ruleID)
                    .font(AgentTypography.font(9, minimum: 8).monospaced())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
            }
            ForEach(group.changes) { change in
                changeRow(change)
            }
        }
        .padding(.vertical, 3)
    }

    private func changeRow(_ change: CodemodPreviewChange) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if change.canApplyAfterReview {
                    Toggle("", isOn: Binding(
                        get: { selectedIDs.contains(change.id) },
                        set: { isOn in
                            if isOn {
                                selectedIDs.insert(change.id)
                            } else {
                                selectedIDs.remove(change.id)
                            }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.burinCheckbox)
                    .disabled(appliedIDs.contains(change.id))
                } else {
                    Image(systemName: "lock.fill")
                        .font(AgentTypography.font(10, minimum: 9))
                        .foregroundColor(.secondary)
                        .frame(width: 18)
                }

                Button {
                    toggleExpanded(change.id)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: expandedIDs.contains(change.id) ? "chevron.down" : "chevron.right")
                            .font(AgentTypography.font(8, minimum: 7))
                            .frame(width: 8)
                        HarnSafetyChip(safety: change.safety)
                        if !change.safety.supportsOneClickApply, change.canApplyAfterReview {
                            Text("preview")
                                .font(AgentTypography.font(9, minimum: 8))
                                .foregroundColor(.secondary)
                        }
                        if appliedIDs.contains(change.id) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.green)
                                .font(AgentTypography.font(10, minimum: 9))
                        } else if failedIDs.contains(change.id) {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.red)
                                .font(AgentTypography.font(10, minimum: 9))
                        }
                    }
                }
                .buttonStyle(.plain)
                .plainButtonHover()
                Spacer()
            }
            if expandedIDs.contains(change.id) {
                if let failureMessage = failureMessages[change.id] {
                    Text(failureMessage)
                        .font(AgentTypography.font(10, minimum: 9))
                        .foregroundColor(.orange)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                CodemodDiffLinesView(diff: change.diff)
            }
        }
        .padding(.leading, 12)
    }

    private func statusRow(_ text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: failedIDs.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundColor(failedIDs.isEmpty ? .green : .orange)
            Text(text)
                .font(AgentTypography.font(10, minimum: 9))
                .foregroundColor(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func toggleExpanded(_ id: String) {
        if expandedIDs.contains(id) {
            expandedIDs.remove(id)
        } else {
            expandedIDs.insert(id)
        }
    }

    private func requestApply(_ changes: [CodemodPreviewChange], title: String) {
        guard !changes.isEmpty else { return }
        pendingApply = PendingApplyRequest(title: title, changes: changes)
    }

    private func apply(_ changes: [CodemodPreviewChange]) {
        let result = CodemodBatchApplier.apply(changes: changes, projectRoot: projectRoot)
        appliedIDs.formUnion(result.appliedChangeIDs)
        failedIDs.subtract(result.appliedChangeIDs)
        failedIDs.formUnion(result.failures.map(\.changeID))
        for changeID in result.appliedChangeIDs {
            failureMessages[changeID] = nil
        }
        for failure in result.failures {
            failureMessages[failure.changeID] = failure.message
        }
        selectedIDs.subtract(result.appliedChangeIDs)
        if !result.appliedPaths.isEmpty {
            NotificationCenter.default.post(
                name: .agentFilesChanged,
                object: nil,
                userInfo: ["files": Array(result.appliedPaths).sorted()]
            )
        }
        if result.failures.isEmpty {
            statusText = String(localized: "Applied changes: \(result.appliedCount).")
        } else {
            statusText = String(localized: "Applied changes: \(result.appliedCount). Failed changes: \(result.failures.count).")
        }
    }
}

private struct PendingApplyRequest: Identifiable {
    let id = UUID()
    let title: String
    let changes: [CodemodPreviewChange]

    var confirmLabel: String {
        "Apply \(changes.count) \(changes.count == 1 ? "change" : "changes")"
    }

    var message: String {
        "Burin will apply the reviewed codemod patches to disk. " +
            "Patches that no longer match the current file are skipped."
    }
}

private struct CodemodChangeGroup: Identifiable {
    let ruleID: String
    let path: String
    let changes: [CodemodPreviewChange]

    var id: String { "\(ruleID)::\(path)" }
    var fileName: String { (path as NSString).lastPathComponent }
}

private struct CodemodChangeGroupKey: Hashable {
    let ruleID: String
    let path: String
}

private struct CodemodDiffLinesView: View {
    let diff: String

    private var lines: [String] {
        diff.components(separatedBy: "\n").filter { !$0.isEmpty }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(AgentTypography.font(10, minimum: 9).monospaced())
                        .foregroundColor(foreground(for: line))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(background(for: line))
                        .textSelection(.enabled)
                }
            }
        }
        .frame(maxHeight: 220)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
        .continuousCornerRadius(BurinCornerRadius.xs)
    }

    private func foreground(for line: String) -> Color {
        if line.hasPrefix("@@") { return BurinColors.textDimmed }
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return .green }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return .red }
        return .secondary
    }

    private func background(for line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return Color.green.opacity(0.08) }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return Color.red.opacity(0.08) }
        return Color.clear
    }
}
