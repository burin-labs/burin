//
//  BackgroundTaskSidebarView+Controls.swift
//  burin
//
//  Lifecycle controls (Cancel / Continue / Retask) and the persisted
//  directive history rendered in the Background Tasks sidebar detail pane.
//

import AppKit
import SwiftUI

extension BackgroundTaskSidebarView {

    @ViewBuilder
    func controlsSection(for task: BackgroundTaskSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitleText(String(localized: "Controls"))
            HStack(spacing: 8) {
                workerControlButton(
                    label: String(localized: "Cancel"),
                    icon: "stop.circle.fill",
                    tint: .red,
                    enabled: task.canCancel
                ) {
                    pendingCancelConfirmation = task
                }

                workerControlButton(
                    label: String(localized: "Continue\u{2026}"),
                    icon: "arrow.uturn.right.circle.fill",
                    tint: .accentColor,
                    enabled: task.isResumable
                ) {
                    pendingDirectiveSheet = WorkerDirectiveSheetContext(task: task, kind: .continue)
                }

                workerControlButton(
                    label: String(localized: "Retask\u{2026}"),
                    icon: "rectangle.split.3x1",
                    tint: .accentColor,
                    enabled: task.canRetask
                ) {
                    pendingDirectiveSheet = WorkerDirectiveSheetContext(task: task, kind: .retask)
                }

                Spacer()
            }

            Text(controlsHint(for: task))
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    func directivesSection(for task: BackgroundTaskSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitleText(String(localized: "Instructions"))
            VStack(alignment: .leading, spacing: 8) {
                ForEach(task.directives.sorted { $0.issuedAt < $1.issuedAt }) { directive in
                    directiveRow(directive)
                }
            }
        }
    }

    func submitDirective(context: WorkerDirectiveSheetContext, instruction: String) {
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            pendingDirectiveSheet = nil
            return
        }
        switch context.kind {
        case .cancel:
            store.cancelTask(id: context.task.id, reason: trimmed)
        case .continue:
            store.requestContinue(id: context.task.id, instruction: trimmed)
        case .retask:
            store.requestRetask(id: context.task.id, instruction: trimmed)
        }
        pendingDirectiveSheet = nil
    }

    @ViewBuilder
    private func directiveRow(_ directive: WorkerDirective) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: directive.kind.iconName)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(directiveTint(directive.kind))
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(directive.kind.label)
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                    Spacer()
                    Text(directive.issuedAt.formatted(date: .abbreviated, time: .standard))
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                }
                if let instruction = directive.instruction, !instruction.isEmpty {
                    Text(instruction)
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.35))
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func directiveTint(_ kind: WorkerDirectiveKind) -> Color {
        switch kind {
        case .cancel: return .red
        case .continue: return BurinColors.accent
        case .retask: return .orange
        }
    }

    private func controlsHint(for task: BackgroundTaskSnapshot) -> String {
        if task.canCancel {
            return "Cancel stops the running pipeline at its next safe checkpoint. Continue and Retask are available once the worker reaches a terminal state."
        }
        if task.isResumable {
            return "Continue resumes the worker with a follow-up instruction. Retask spawns a related child task that inherits this worker's context."
        }
        return "Lifecycle controls become available once the worker reports a terminal status (completed, failed, or cancelled)."
    }

    @ViewBuilder
    private func workerControlButton(
        label: String,
        icon: String,
        tint: Color,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.burin(BurinFontSize.body))
                Text(label)
                    .font(.burin(BurinFontSize.body, weight: .medium))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(tint.opacity(enabled ? 0.12 : 0.04))
            .foregroundColor(enabled ? tint : .secondary)
            .continuousCornerRadius(BurinCornerRadius.sm)
        }
        .buttonStyle(.plain)
        .plainButtonHover()
        .disabled(!enabled)
        .help(enabled ? "" : "Unavailable for this worker's current status")
    }

    private func sectionTitleText(_ title: String) -> some View {
        Text(title)
            .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
    }
}
