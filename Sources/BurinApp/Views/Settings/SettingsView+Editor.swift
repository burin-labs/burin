//
//  SettingsView+Editor.swift
//  burin
//
//  Settings sections: optional editor parts, rule engine, and recovery copies.
//

import SwiftUI
import BurinCore

extension SettingsView {

    // MARK: - Editor features

    var editorFeaturesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(SettingsRow.showMinimap.section)
                .font(.system(.headline))
                .foregroundColor(BurinColors.accent)

            SettingsToggle(.showMinimap, isOn: editorFeatureBinding(.minimap))
            SettingsToggle(.showRunConfigurations, isOn: editorFeatureBinding(.runConfigurations))
        }
        .settingsSectionCard()
    }

    private func editorFeatureBinding(_ feature: EditorFeature) -> Binding<Bool> {
        Binding(
            get: { editorFeatures.isEnabled(feature) },
            set: { editorFeatures.setEnabled(feature, $0) }
        )
    }

    // MARK: - Rule engine

    var ruleEngineSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(SettingsRow.liveRuleDiagnostics.section)
                .font(.system(.headline))
                .foregroundColor(BurinColors.accent)

            SettingsToggle(.liveRuleDiagnostics, isOn: $ruleEngineEnabled)

            HStack(alignment: .top, spacing: 14) {
                ruleEngineTextEditor(
                    title: String(localized: "Rule directories"),
                    text: $ruleEngineRuleDirsText
                )
                ruleEngineTextEditor(
                    title: String(localized: "Rule packs"),
                    text: $ruleEngineRulePacksText
                )
            }
            .disabled(!ruleEngineEnabled)

            HStack(spacing: 10) {
                Button {
                    saveRuleEngineSettings()
                } label: {
                    Label("Save", systemImage: "checkmark.circle")
                }
                .buttonStyle(.burinPrimary)

                if let ruleEngineSaveMessage {
                    Text(ruleEngineSaveMessage)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(ruleEngineSaveMessage == "Saved" ? .secondary : BurinColors.danger)
                }

                Spacer()
            }
        }
        .settingsSectionCard()
    }

    private func ruleEngineTextEditor(title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
            TextEditor(text: text)
                .font(.system(.body, design: .monospaced))
                .scrollContentBackground(.hidden)
                .frame(height: 82)
                .padding(6)
                .background(BurinColors.surfaceSubtle)
                .continuousCornerRadius(BurinCornerRadius.md)
                .overlay(
                    RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                        .stroke(BurinColors.border, lineWidth: 1)
                )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func saveRuleEngineSettings() {
        do {
            try ruleEngineSettings.save(
                enabled: ruleEngineEnabled,
                ruleDirsText: ruleEngineRuleDirsText,
                rulePacksText: ruleEngineRulePacksText
            )
            ruleEngineSaveMessage = "Saved"
            LSPManager.shared.restartRuleEngine()
        } catch {
            ruleEngineSaveMessage = error.localizedDescription
        }
    }

    // MARK: - Auto save

    var autoSaveSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(SettingsL10n.EditorSettings.recoveryCopies)
                .font(.system(.headline))
                .foregroundColor(BurinColors.accent)

            Text(SettingsL10n.EditorSettings.recoveryCopiesHelp)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(BurinColors.textMuted)

            SettingsToggle(.keepRecoveryCopies, isOn: $autoSaveService.isEnabled)

            Divider()

            HStack {
                Text(SettingsL10n.EditorSettings.saveTrigger)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                Spacer()
                Picker(SettingsL10n.EditorSettings.saveTrigger, selection: $autoSaveService.saveMode) {
                    ForEach(AutoSaveService.SaveMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .settingsPicker()
            }
            .disabled(!autoSaveService.isEnabled)

            if autoSaveService.saveMode != .focusLoss {
                HStack {
                    Text(SettingsL10n.EditorSettings.interval)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    Spacer()
                    Picker(SettingsL10n.EditorSettings.interval, selection: $autoSaveService.interval) {
                        ForEach(AutoSaveService.Interval.allCases) { preset in
                            Text(preset.label).tag(preset)
                        }
                    }
                    .settingsPicker()
                }
                .disabled(!autoSaveService.isEnabled)
            }
        }
        .settingsSectionCard()
        .settingsSearchAnchor(SettingsRegistry.recoveryCopies)
    }
}
