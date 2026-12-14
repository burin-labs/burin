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
        VStack(alignment: .leading, spacing: 16) {
            Text(SettingsRow.reduceMotion.section)
                .font(.system(.headline))
                .foregroundColor(BurinColors.accent)

            SettingsToggle(.reduceMotion, isOn: $accessibilityPreferences.reduceMotionEnabled)
            SettingsToggle(.screenReaderAgentOutput, isOn: $accessibilityPreferences.screenReaderAgentOutputEnabled)
            SettingsToggle(.singleHandInput, isOn: singleHandInputBinding)
        }
        .settingsSectionCard()

        VStack(alignment: .leading, spacing: 14) {
            Text(SettingsRow.fontScaling.title)
                .font(.system(.headline))
                .foregroundColor(BurinColors.accent)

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
        }
        .settingsSectionCard()
        .settingsSearchAnchor(SettingsRow.fontScaling)

        VStack(alignment: .leading, spacing: 10) {
            Text(SettingsRow.assistiveCommands.title)
                .font(.system(.headline))
                .foregroundColor(BurinColors.accent)

            Text(assistiveCommandHelp)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.gray)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .settingsSectionCard()
        .settingsSearchAnchor(SettingsRow.assistiveCommands)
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
        or burin://assistive/open-file?path=/tmp/App.swift&line=12 from Voice Control, \
        Shortcuts, switch control, or gaze tools.
        """
    }

    private func fontScaleControl(title: String, value: Binding<Int>) -> some View {
        HStack(spacing: 14) {
            Text(title)
                .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                .frame(width: 140, alignment: .leading)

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
