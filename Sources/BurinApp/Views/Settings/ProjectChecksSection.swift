//
//  ProjectChecksSection.swift
//  burin
//
//  "How Burin checks this project": the command Burin runs for each check,
//  where it came from, and a way to set or clear your own. Reads and writes
//  through `knowledge/memory` (`ProjectMemoryClient`), the same path the
//  TUI's `/checks` runs, so both surfaces show one answer.
//

import BurinCore
import SwiftUI

struct ProjectChecksSection: View {
    let projectRoot: String

    @State private var rows: [ProjectCheckRow] = []
    @State private var loadError: String?
    @State private var editing: ProjectCheckEdit?
    @State private var isBusy = false

    private var client: ProjectMemoryClient { ProjectMemoryClient(projectRoot: projectRoot) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(SettingsRow.projectChecks.title)
                .font(.system(.headline))
                .foregroundColor(BurinColors.accent)
            Text(SettingsRow.projectChecks.help)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(BurinColors.textMuted)
            if let loadError {
                Text(loadError)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.danger.opacity(0.85))
            }
            ForEach(rows) { row in
                checkRow(row)
            }
        }
        .settingsSectionCard()
        .settingsSearchAnchor(SettingsRow.projectChecks)
        .task(id: projectRoot) { await perform { try await client.checks() } }
    }

    @ViewBuilder
    private func checkRow(_ row: ProjectCheckRow) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(SettingsL10n.ProjectChecks.label(row.intent))
                .font(.burin(BurinFontSize.body, weight: .semibold))
                .frame(width: 64, alignment: .leading)
            if editing?.intent == row.intent {
                VStack(alignment: .leading, spacing: 6) {
                    TextField(SettingsL10n.ProjectChecks.command, text: Binding(
                        get: { editing?.command ?? "" }, set: { editing?.command = $0 }
                    ))
                    .textFieldStyle(.burin)
                    .font(.burin(BurinFontSize.body).monospaced())
                    .onSubmit { save() }
                    TextField(SettingsL10n.ProjectChecks.folder, text: Binding(
                        get: { editing?.cwd ?? "" }, set: { editing?.cwd = $0 }
                    ))
                    .textFieldStyle(.burin)
                    .font(.burin(BurinFontSize.caption).monospaced())
                    .onSubmit { save() }
                }
                Button(L10n.Common.save) { save() }
                    .buttonStyle(.burinPrimary)
                    .disabled(isBusy || (editing?.command ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
                Button(L10n.Common.cancel) { editing = nil }
                    .buttonStyle(.burinStandard)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    if !row.command.isEmpty {
                        Text(row.command)
                            .font(.burin(BurinFontSize.body).monospaced())
                            .textSelection(.enabled)
                    }
                    Text(row.originText)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(BurinColors.textMuted)
                }
                Spacer()
                Button(row.command.isEmpty ? SettingsL10n.ProjectChecks.setCommand : SettingsL10n.ProjectChecks.edit) {
                    editing = ProjectCheckEdit(row: row)
                }
                .buttonStyle(.burinStandard)
                .disabled(isBusy)
                if row.userSet {
                    Button(SettingsL10n.ProjectChecks.clear) {
                        Task { await perform { try await client.clearCheck(intent: row.intent) } }
                    }
                    .buttonStyle(.burinStandard)
                    .disabled(isBusy)
                }
            }
        }
    }

    private func save() {
        guard let edit = editing,
              !edit.command.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        Task {
            await perform { try await client.setCheck(edit) }
            if loadError == nil { editing = nil }
        }
    }

    private func perform(_ operation: @escaping @Sendable () async throws -> [ProjectCheckRow]) async {
        isBusy = true
        defer { isBusy = false }
        do {
            rows = try await operation()
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
    }
}
