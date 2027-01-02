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
            fontScaleControl(
                title: String(localized: "UI chrome"),
                value: Binding(
                    get: { themeManager.fontSizeAdjustment },
                    set: { themeManager.fontSizeAdjustment = $0 }
                )
            )
            fontScaleControl(
                title: String(localized: "Editor"),
                value: Binding(
                    get: { themeManager.editorFontSizeAdjustment },
                    set: { themeManager.editorFontSizeAdjustment = $0 }
                )
            )
            fontScaleControl(
                title: String(localized: "Agent transcript"),
                value: Binding(
                    get: { themeManager.agentTranscriptFontSizeAdjustment },
                    set: { themeManager.agentTranscriptFontSizeAdjustment = $0 }
                )
            )

            Button("Reset font scaling") {
                themeManager.resetAllFontScales()
            }
            .buttonStyle(.burinStandard)
        } header: {
            SettingsSectionHeader(SettingsRow.fontScaling.title, anchor: .row(.fontScaling))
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

    private func fontScaleControl(title: String, value: Binding<Int>) -> some View {
        SettingsControlRow(title) {
            Stepper(
                value: value,
                in: -4...10,
                step: 1,
                label: {
                    Text("\(value.wrappedValue >= 0 ? "+" : "")\(value.wrappedValue) pt")
                        .font(.burin(BurinFontSize.body))
                        .frame(width: 56, alignment: .trailing)
                }
            )
        }
    }
}
