//
//  WorkspaceReanchorConfirmationSheet.swift
//  BurinApp
//

import SwiftUI

struct WorkspaceReanchorConfirmationSheet: View {
    let currentPath: String
    let request: WorkspaceReanchorRequest
    let onCancel: () -> Void
    let onConfirm: (Bool, Bool) -> Void

    @State private var carryConversation: Bool
    @State private var compactTranscript: Bool

    init(
        currentPath: String,
        request: WorkspaceReanchorRequest,
        onCancel: @escaping () -> Void,
        onConfirm: @escaping (Bool, Bool) -> Void
    ) {
        self.currentPath = currentPath
        self.request = request
        self.onCancel = onCancel
        self.onConfirm = onConfirm
        _carryConversation = State(initialValue: request.carryConversation)
        _compactTranscript = State(initialValue: request.compactTranscript)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "scope")
                    .font(.burin(BurinFontSize.title))
                    .foregroundColor(BurinColors.accent)
                Text("Re-anchor Workspace")
                    .font(.burin(BurinFontSize.headline, weight: .semibold))
                Spacer()
            }

            VStack(alignment: .leading, spacing: 8) {
                pathBlock(title: String(localized: "From"), path: currentPath)
                pathBlock(title: String(localized: "To"), path: request.path)
            }

            VStack(alignment: .leading, spacing: 10) {
                Toggle("Carry conversation history", isOn: $carryConversation)
                Toggle("Compact transcript before switching", isOn: $compactTranscript)
                    .disabled(!carryConversation)
                Text("Tool permissions will reset to the target workspace's policy.")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            }
            .onChange(of: carryConversation) { _, carries in
                if !carries {
                    compactTranscript = false
                }
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(.burinStandard)
                    .keyboardShortcut(.cancelAction)
                Button {
                    onConfirm(carryConversation, compactTranscript && carryConversation)
                } label: {
                    Label("Re-anchor", systemImage: "scope")
                }
                .buttonStyle(.burinPrimary)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private func pathBlock(title: String, path: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.burin(BurinFontSize.label, weight: .medium))
                .foregroundColor(BurinColors.textMuted)
            Text(path)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(3)
        }
    }
}
