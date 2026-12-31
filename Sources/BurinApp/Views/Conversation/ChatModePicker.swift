//
//  ChatModePicker.swift
//  burin
//

import SwiftUI

/// How the assistant responds: a quiet menu in the composer, beside the model.
struct ChatModePicker: View {
    let mode: ChatMode
    let onSelect: (ChatMode) -> Void

    /// Research is a kind of asking, so Ask stands for both.
    private var shownMode: ChatMode { mode == .research ? .ask : mode }

    var body: some View {
        Menu {
            Picker("Mode", selection: Binding(get: { shownMode }, set: { onSelect($0) })) {
                ForEach(ChatMode.visibleCases, id: \.self) { mode in
                    Label(mode.displayName, systemImage: mode.icon)
                        .help(mode.description)
                        .tag(mode)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: BurinSpacing.xs) {
                Image(systemName: shownMode.icon)
                Text(shownMode.displayName)
                Image(systemName: "chevron.down")
                    .font(.burin(BurinFontSize.micro, weight: .medium))
            }
            .burinQuietChip()
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(shownMode.description)
        .accessibilityLabel("Mode")
        .accessibilityValue(shownMode.displayName)
        .accessibilityHint(shownMode.description)
        .accessibilityIdentifier("chat-mode-picker")
    }
}
