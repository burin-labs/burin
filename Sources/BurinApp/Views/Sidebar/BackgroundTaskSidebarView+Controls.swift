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

    /// Offers only what this task allows now. A finished task that kept no
    /// transcript allows nothing, so it has no section.
    @ViewBuilder
    func controlsSection(for task: BackgroundTaskSnapshot) -> some View {
        if task.canCancel || task.isResumable || task.canRetask {
            VStack(alignment: .leading, spacing: 6) {
                sectionTitleText(String(localized: "Controls"))
                FlowLayout(spacing: 8) {
                    if task.canCancel {
                        workerControlButton(
                            label: String(localized: "Cancel"), icon: "stop.circle.fill", tint: .red
                        ) {
                            pendingCancelConfirmation = task
                        }
                    }
                    if task.isResumable {
                        workerControlButton(
                            label: String(localized: "Continue\u{2026}"),
                            icon: "arrow.uturn.right.circle.fill", tint: .accentColor
                        ) {
                            pendingDirectiveSheet = WorkerDirectiveSheetContext(task: task, kind: .continue)
                        }
                    }
                    if task.canRetask {
                        workerControlButton(
                            label: String(localized: "Retask\u{2026}"), icon: "rectangle.split.3x1", tint: .accentColor
                        ) {
                            pendingDirectiveSheet = WorkerDirectiveSheetContext(task: task, kind: .retask)
                        }
                    }
                }

                Text(task.canCancel
                    ? String(localized: "Cancel stops this task at its next safe point.")
                    : String(localized: "Continue gives this task another instruction. Retask starts a new task that knows what this one did."))
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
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

    @ViewBuilder
    private func workerControlButton(
        label: String,
        icon: String,
        tint: Color,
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
            .background(tint.opacity(0.12))
            .foregroundColor(tint)
            .continuousCornerRadius(BurinCornerRadius.sm)
        }
        .buttonStyle(.plain)
        .plainButtonHover()
    }

    private func sectionTitleText(_ title: String) -> some View {
        Text(title)
            .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
    }
}
