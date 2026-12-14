//
//  TurnRewindPickerSheet.swift
//  burin
//
//  Escape-Escape picker: choose the message to rewind to. Choosing one opens
//  the rewind preview for that turn.
//

import SwiftUI

struct TurnRewindPickerSheet: View {
    let turns: [ChatEntry]
    let onChoose: (UUID) -> Void
    let onCancel: () -> Void

    @State private var selection: UUID?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label("Rewind to before a message", systemImage: "arrow.uturn.backward.circle")
                .font(AgentTypography.font(13, weight: .semibold, minimum: 12))
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

            Divider()

            List(turns, selection: $selection) { turn in
                VStack(alignment: .leading, spacing: 2) {
                    Text(turn.text.trimmingCharacters(in: .whitespacesAndNewlines))
                        .font(AgentTypography.font(12, minimum: 11))
                        .lineLimit(2)
                    Text(turn.timestamp, style: .time)
                        .font(AgentTypography.font(11, minimum: 10))
                        .foregroundColor(.secondary)
                }
                .tag(turn.id)
            }
            .listStyle(.inset)
            .accessibilityIdentifier("turn-rewind-picker-list")
            .onKeyPress(.return) {
                choose()
                return .handled
            }

            Divider()

            HStack {
                Spacer()
                Button("Cancel") {
                    onCancel()
                    dismiss()
                }
                .buttonStyle(.burinStandard)
                .keyboardShortcut(.cancelAction)
                Button("Continue") { choose() }
                    .buttonStyle(.burinPrimary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selection == nil)
            }
            .controlSize(.small)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        // Grow with the turns up to a cap; a short history needs no empty list.
        .frame(width: 480, height: min(320, 100 + CGFloat(turns.count) * 40))
        .onAppear { selection = turns.first?.id }
    }

    private func choose() {
        guard let selection else { return }
        dismiss()
        onChoose(selection)
    }
}

extension View {
    /// The Escape-Escape picker and the per-turn rewind preview, shared by
    /// every chat surface.
    func turnRewindSheets(conversation: ConversationManager, isPickerPresented: Binding<Bool>) -> some View {
        modifier(TurnRewindSheets(conversation: conversation, isPickerPresented: isPickerPresented))
    }
}

private struct TurnRewindSheets: ViewModifier {
    @ObservedObject var conversation: ConversationManager
    @Binding var isPickerPresented: Bool

    func body(content: Content) -> some View {
        content
            .sheet(item: $conversation.pendingTurnRewindPreview) { preview in
                TurnRewindPreviewSheet(
                    preview: preview,
                    onApply: { restoreFiles, dontShowAgain in
                        Task { _ = await conversation.applyPendingTurnRewind(restoreFiles: restoreFiles, dontShowAgain: dontShowAgain) }
                    },
                    onCancel: { conversation.pendingTurnRewindPreview = nil }
                )
            }
            .sheet(isPresented: $isPickerPresented) {
                TurnRewindPickerSheet(
                    turns: conversation.rewindableTurns,
                    onChoose: { id in
                        isPickerPresented = false
                        // The preview is its own sheet; present it once this one has gone.
                        Task { @MainActor in await conversation.prepareTurnRewind(entryId: id) }
                    },
                    onCancel: { isPickerPresented = false }
                )
            }
    }
}
