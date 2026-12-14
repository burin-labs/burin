//
//  WorktreeLifecycleCommandListView.swift
//  burin
//
//  Structured setup/teardown command editor for worktree lifecycle plans.
//

import SwiftUI
import BurinCore

struct WorktreeLifecycleCommandListView: View {
    let title: String
    let addLabel: String
    let phase: WorktreeLifecyclePhase
    @Binding var commands: [WorktreeLifecycleCommand]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                Spacer()
                Button {
                    addCommand()
                } label: {
                    Image(systemName: "plus.circle")
                }
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(addLabel)
                .accessibilityLabel(addLabel)
            }

            ForEach($commands) { command in
                WorktreeLifecycleCommandEditorView(
                    command: command,
                    onRemove: { removeCommand(id: command.wrappedValue.id) }
                )
            }
        }
    }

    private func addCommand() {
        commands.append(WorktreeLifecycleCommand(
            id: "user-\(phase.rawValue)-\(UUID().uuidString.prefix(8).lowercased())",
            label: phase == .setup ? L10n.Worktrees.setupCommand : L10n.Worktrees.teardownCommand,
            command: "",
            workingDirectory: ".",
            timeoutSeconds: phase == .setup ? 900 : 300,
            reason: "Edited in the worktree manager."
        ))
    }

    private func removeCommand(id: String) {
        commands.removeAll { $0.id == id }
    }
}

private struct WorktreeLifecycleCommandEditorView: View {
    @Binding var command: WorktreeLifecycleCommand
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Toggle("", isOn: $command.enabled)
                    .labelsHidden()
                TextField(L10n.Worktrees.commandLabel, text: $command.label)
                    .font(.burin(BurinFontSize.label))
                Button(role: .destructive, action: onRemove) {
                    Image(systemName: "trash")
                }
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(L10n.Worktrees.removeCommand)
                .accessibilityLabel(L10n.Worktrees.removeCommand)
            }

            TextEditor(text: $command.command)
                .font(.burin(BurinFontSize.label))
                .frame(height: command.command.contains("\n") ? 88 : 52)
                .border(Color.secondary.opacity(0.25))
                .accessibilityLabel(L10n.Worktrees.commandBody)

            HStack(spacing: 8) {
                TextField(L10n.Worktrees.commandWorkingDirectory, text: $command.workingDirectory)
                    .font(.burin(BurinFontSize.label))
                    .textFieldStyle(.burin)
                Stepper(value: $command.timeoutSeconds, in: 1...7_200, step: 60) {
                    Text("\(L10n.Worktrees.commandTimeout): \(command.timeoutSeconds)s")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(8)
        .background(Color.secondary.opacity(0.08))
        .continuousCornerRadius(BurinCornerRadius.sm)
    }
}
