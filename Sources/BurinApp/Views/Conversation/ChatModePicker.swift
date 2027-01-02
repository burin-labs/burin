//
//  ChatModePicker.swift
//  burin
//

import SwiftUI

/// How the assistant responds: a quiet menu in the composer, beside the model.
struct ChatModePicker: View {
    let mode: ChatMode
    let onSelect: (ChatMode) -> Void

    var body: some View {
        Menu {
            Picker("Mode", selection: Binding(get: { mode }, set: { onSelect($0) })) {
                ForEach(ChatMode.allCases, id: \.self) { mode in
                    Label(mode.displayName, systemImage: mode.icon)
                        .help(mode.description)
                        .tag(mode)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: BurinSpacing.xs) {
                Image(systemName: mode.icon)
                Text(mode.displayName)
                Image(systemName: "chevron.down")
                    .font(.burin(BurinFontSize.micro, weight: .medium))
            }
            .burinQuietChip()
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(mode.description)
        .accessibilityLabel("Mode")
        .accessibilityValue(mode.displayName)
        .accessibilityHint(mode.description)
        .accessibilityIdentifier("chat-mode-picker")
    }
}
