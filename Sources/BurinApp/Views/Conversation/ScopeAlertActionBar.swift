//
//  ScopeAlertActionBar.swift
//  BurinApp
//

import SwiftUI
import BurinCore

struct ScopeAlertActionBar: View {
    let context: ScopeAlertReminderContext
    let onAddRoot: () -> Void
    let onReanchor: () -> Void
    /// Handoff to a new window. A surface without the handoff plumbing passes
    /// nil and the menu is omitted.
    var onOpenInLocalWindow: (() -> Void)?
    let onIgnore: () -> Void

    init(
        context: ScopeAlertReminderContext,
        onAddRoot: @escaping () -> Void,
        onReanchor: @escaping () -> Void,
        onOpenInLocalWindow: (() -> Void)? = nil,
        onIgnore: @escaping () -> Void
    ) {
        self.context = context
        self.onAddRoot = onAddRoot
        self.onReanchor = onReanchor
        self.onOpenInLocalWindow = onOpenInLocalWindow
        self.onIgnore = onIgnore
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundColor(.orange)
                    .font(.burin(BurinFontSize.bodyLarge))
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Scope alert")
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                    Text(context.message)
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 8) {
                Button(action: onAddRoot) {
                    Label(context.addRootLabel, systemImage: "folder.badge.plus")
                }
                .buttonStyle(.burinStandard)
                .disabled(context.suggestedRootPath == nil)
                .help(context.suggestedRootPath ?? "No outside root path was found in this reminder.")

                Button(action: onReanchor) {
                    Label(context.reanchorLabel, systemImage: "scope")
                }
                .buttonStyle(.burinStandard)
                .disabled(context.suggestedRootPath == nil)
                .help(context.suggestedRootPath ?? "No outside root path was found in this reminder.")

                if let onOpenInLocalWindow {
                    Button(action: onOpenInLocalWindow) {
                        Label("Open in new window", systemImage: "macwindow.badge.plus")
                    }
                    .buttonStyle(.burinStandard)
                    .disabled(context.suggestedRootPath == nil)
                    .help(context.suggestedRootPath ?? "No outside root path was found in this reminder.")
                }

                Spacer(minLength: 8)

                Button(action: onIgnore) {
                    Label("Ignore", systemImage: "xmark")
                }
                .buttonStyle(.burinStandard)
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(BurinColors.surfaceSubtle)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        )
    }
}
