//
//  QuickSteerSheet.swift
//  burin
//

import BurinCore
import SwiftUI

/// Mid-turn steering: type a note, say when the agent should see it, send.
///
/// Finish step and Deliver now send a user message through prompt delivery.
/// Audit only saves a session note through Harn's reminder boundary. This
/// sheet does not expose reminder dedupe or TTL controls.
struct QuickSteerSheet: View {
    @State private var bodyText = ""
    @State private var mode: ReminderDeliveryMode = .interruptImmediate

    let availableModes: [ReminderDeliveryMode]
    let onCancel: () -> Void
    let onSubmit: (String, ReminderDeliveryMode) -> Void

    private var trimmedBody: String {
        bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var selectableModes: [ReminderDeliveryMode] {
        availableModes
    }

    private var presentation: SteeringModePresentation { mode.presentation }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.Steering.title)
                .font(.title3.weight(.semibold))

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.Steering.messagePrompt)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)

                TextEditor(text: $bodyText)
                    .font(.burin(BurinFontSize.body))
                    .proseWritingTools()
                    .frame(minHeight: 110)
                    .overlay(
                        RoundedRectangle(cornerRadius: BurinCornerRadius.sm)
                            .stroke(Color.secondary.opacity(0.25))
                    )
                    .accessibilityLabel(L10n.Steering.messagePrompt)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.Steering.deliveryHeading)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)

                if selectableModes.isEmpty {
                    Text(L10n.Steering.quickSteerUnavailable)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                } else {
                    Picker(L10n.Steering.deliveryHeading, selection: $mode) {
                        ForEach(selectableModes, id: \.self) { mode in
                            Text(mode.presentation.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    // The segment alone still does not say what happens to the
                    // message, which is the whole question. This line does.
                    Text(presentation.detail)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Spacer()
                Button(L10n.Steering.cancel, action: onCancel)
                    .buttonStyle(.burinStandard)
                    .keyboardShortcut(.cancelAction)
                Button(presentation.submitTitle) {
                    onSubmit(trimmedBody, mode)
                }
                .buttonStyle(.burinPrimary)
                .keyboardShortcut(.defaultAction)
                .disabled(trimmedBody.isEmpty || !selectableModes.contains(mode))
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear(perform: reconcileModeSelection)
        .onChange(of: availableModes) { _, _ in
            reconcileModeSelection()
        }
    }

    private func reconcileModeSelection() {
        guard !selectableModes.contains(mode),
              let fallback = selectableModes.first
        else {
            return
        }
        mode = fallback
    }
}
