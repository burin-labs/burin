//
//  SettingsView+Accessibility.swift
//  burin
//
//  Settings for assistive input, screen-reader output, motion, and
//  independently scalable text surfaces.
//

import SwiftUI

extension SettingsView {
    @ViewBuilder
    var accessibilitySection: some View {
        Section {
            SettingsToggle(.reduceMotion, isOn: $accessibilityPreferences.reduceMotionEnabled)
            SettingsToggle(.screenReaderAgentOutput, isOn: $accessibilityPreferences.screenReaderAgentOutputEnabled)
            SettingsToggle(.singleHandInput, isOn: singleHandInputBinding)
        } header: {
            SettingsSectionHeader(SettingsRow.reduceMotion.section)
        }

        Section {
            zoomControl(String(localized: "Whole app"), .ui)
            zoomControl(String(localized: "Editor text"), .editor)
            zoomControl(String(localized: "Chat text"), .agentTranscript)

            Button("Reset text sizes") {
                BurinZoom.shared.reset()
            }
            .buttonStyle(.burinStandard)
        } header: {
            SettingsSectionHeader(SettingsRow.fontScaling.title, anchor: .row(.fontScaling))
        } footer: {
            Text("Editor and chat text sizes are relative to the whole app.")
                .font(.burin(BurinFontSize.label))
        }

        Section {
            Text(assistiveCommandHelp)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(BurinColors.textMuted)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        } header: {
            SettingsSectionHeader(SettingsRow.assistiveCommands.title, anchor: .row(.assistiveCommands))
        }
    }

    private var singleHandInputBinding: Binding<Bool> {
        Binding(
            get: { accessibilityPreferences.singleHandInputEnabled },
            set: { enabled in
                accessibilityPreferences.singleHandInputEnabled = enabled
                if enabled {
                    keybindingsManager.applySingleHandProfile()
                }
            }
        )
    }

    private var assistiveCommandHelp: String {
        """
        Use burin://assistive/focus-chat, burin://assistive/dictate?text=Run%20tests, \
        or burin://assistive/open-file?path=Sources/App.swift&line=12 from Voice Control, \
        Shortcuts, switch control, or gaze tools.
        """
    }

    private func zoomControl(_ title: String, _ area: BurinZoomArea) -> some View {
        let step = BurinZoom.shared[area]
        return SettingsControlRow(title) {
            Stepper(
                value: Binding(get: { step }, set: { BurinZoom.shared[area] = $0 }),
                in: BurinZoom.steps,
                label: {
                    Text("\(100 + step * 10)%")
                        .font(.burin(BurinFontSize.body))
                        .monospacedDigit()
                }
            )
        }
    }
}
