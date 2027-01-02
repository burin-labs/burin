//
//  TurnRewindPreviewSheet.swift
//  burin
//

import BurinCore
import SwiftUI

struct TurnRewindPreviewSheet: View {
    let preview: TurnRewindPreview
    /// Whether to restore files, and whether to skip this preview next time.
    let onApply: (_ restoreFiles: Bool, _ dontShowAgain: Bool) -> Void
    let onCancel: () -> Void

    @State private var dontShowAgain = false
    @Environment(\.dismiss) private var dismiss

    private struct Group: Identifiable {
        let action: HarnWorkspaceCheckpointEntry.Action
        let title: String
        let symbol: String
        var entries: [HarnWorkspaceCheckpointEntry] = []
        var id: String { action.rawValue }
    }

    private var groups: [Group] {
        let groups = [
            Group(action: .restore, title: L10n.Rewind.restoredGroup, symbol: "arrow.triangle.2.circlepath"),
            Group(action: .recreate, title: L10n.Rewind.recreatedGroup, symbol: "plus.circle"),
            Group(action: .delete, title: L10n.Rewind.removedGroup, symbol: "minus.circle"),
            Group(action: .refuse, title: L10n.Rewind.keptGroup, symbol: "hand.raised"),
            Group(action: .fail, title: L10n.Rewind.failedGroup, symbol: "exclamationmark.triangle")
        ]
        return groups.compactMap { group in
            var group = group
            group.entries = preview.restorableEntries.filter { $0.action == group.action }
            return group.entries.isEmpty ? nil : group
        }
    }

    private var canRestoreFiles: Bool {
        preview.restorableEntries.contains { [.restore, .recreate, .delete].contains($0.action) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            filesSection
            footer
        }
        .padding(14)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var filesSection: some View {
        switch preview.files {
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(L10n.Rewind.checking)
                    .font(AgentTypography.font(12, minimum: 11))
                    .foregroundColor(.secondary)
            }
        case .unavailable(let reason):
            message(L10n.Rewind.filesWillStay(reason), symbol: "info.circle")
        case .plan(let plan):
            if groups.isEmpty && plan.irreversible.isEmpty {
                message(L10n.Rewind.noFilesChanged, symbol: "checkmark.circle")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(groups) { group in
                            groupRows(group)
                        }
                        if let effects = ConversationManager.irreversibleSummary(plan.irreversible) {
                            Label(
                                L10n.Rewind.irreversibleActions(effects),
                                systemImage: "exclamationmark.triangle"
                            )
                            .font(AgentTypography.font(12, minimum: 11))
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                }
                .frame(maxHeight: 220)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
            }
        }
    }

    private func groupRows(_ group: Group) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(group.title)
                .font(AgentTypography.font(11, weight: .semibold, minimum: 10))
                .foregroundColor(.secondary)
            ForEach(group.entries, id: \.path) { entry in
                HStack(spacing: 6) {
                    Image(systemName: group.symbol)
                        .font(AgentTypography.font(10, minimum: 10))
                        .foregroundColor(.secondary)
                        .frame(width: 14)
                    Text(entry.path)
                        .font(AgentTypography.font(12, minimum: 11).monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    // The kept section's title already says why; only a failure needs its own reason.
                    if let reason = entry.reason, entry.action == .fail {
                        Text(reason)
                            .font(AgentTypography.font(11, minimum: 10))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    private func message(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .font(AgentTypography.font(12, minimum: 11))
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(L10n.Rewind.dontShowAgain, isOn: $dontShowAgain)
                .toggleStyle(.burinCheckbox)
                .font(AgentTypography.font(11, minimum: 10))
                .help(L10n.Rewind.dontShowAgainHelp)
                .accessibilityIdentifier("turn-rewind-dont-show-again")
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") {
                    onCancel()
                    dismiss()
                }
                .buttonStyle(.burinStandard)
                .keyboardShortcut(.cancelAction)
                Button(canRestoreFiles ? L10n.Rewind.conversationOnly : L10n.Rewind.rewind) {
                    onApply(false, dontShowAgain)
                    dismiss()
                }
                .buttonStyle(.burinStandard)
                .disabled(preview.files == .checking)
                if canRestoreFiles {
                    Button(L10n.Rewind.withFiles, role: .destructive) {
                        onApply(true, dontShowAgain)
                        dismiss()
                    }
                    .buttonStyle(.burinDestructive)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .controlSize(.small)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(L10n.Rewind.toBeforeMessage, systemImage: "arrow.uturn.backward.circle")
                .font(AgentTypography.font(13, weight: .semibold, minimum: 12))
            Text(preview.turnText)
                .font(AgentTypography.font(12, minimum: 11))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Text(L10n.Rewind.branchAvailable)
                .font(AgentTypography.font(11, minimum: 10))
                .foregroundColor(.secondary)
        }
    }
}
