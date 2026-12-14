//
//  SettingsView+Editor.swift
//  burin
//
//  Settings sections: editor profile, feature toggles, and run configurations.
//

import SwiftUI
import BurinCore

extension SettingsView {

    // MARK: - Editor profile

    var editorProfileSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(SettingsRow.editorProfile.title)
                .font(.system(.headline))
                .foregroundColor(BurinColors.accent)

            Text(SettingsRow.editorProfile.help)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.gray)

            HStack(spacing: 12) {
                ForEach(EditorProfile.allCases, id: \.self) { profile in
                    profileOptionCard(profile)
                }
            }
        }
        .settingsSectionCard()
        .settingsSearchAnchor(SettingsRow.editorProfile)
    }

    private func profileOptionCard(_ profile: EditorProfile) -> some View {
        let isSelected = editorProfileManager.profile == profile

        return Button(action: {
            editorProfileManager.profile = profile
                }, label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: profile == .essential ? "leaf" : "gearshape.2")
                        .font(.burin(BurinFontSize.headline))
                        .foregroundColor(BurinColors.accent)
                    Text(profile.rawValue)
                        .font(.burin(BurinFontSize.subheadline, weight: .semibold))
                    Spacer()
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(BurinColors.accent)
                    }
                }

                Text(profile.description)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .background(isSelected ? BurinColors.accent.opacity(0.06) : Color.clear)
            .continuousCornerRadius(BurinCornerRadius.lg)
            .overlay(
                RoundedRectangle(cornerRadius: BurinCornerRadius.lg)
                    .stroke(isSelected ? BurinColors.accent : BurinColors.border, lineWidth: isSelected ? 2 : 1)
            )
        })
        .buttonStyle(.plain)
        .plainButtonHover()
    }

    // MARK: - Feature toggles

    var editorFeaturesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(SettingsRow.editorFeatures.title)
                    .font(.system(.headline))
                    .foregroundColor(BurinColors.accent)

                Spacer()

                if !editorProfileManager.featureOverrides.isEmpty {
                    Button(SettingsL10n.EditorSettings.resetToProfileDefaults) {
                        editorProfileManager.resetToProfileDefaults()
                    }
                    .font(.burin(BurinFontSize.label))
                    .buttonStyle(.borderless)
                    .foregroundColor(BurinColors.accent)
                }
            }

            Text(SettingsRow.editorFeatures.help)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.gray)

            ForEach(ProfileFeature.allCases, id: \.rawValue) { feature in
                featureToggleRow(feature)
            }
        }
        .settingsSectionCard()
        .settingsSearchAnchor(SettingsRow.editorFeatures)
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
                        .foregroundColor(ruleEngineSaveMessage == "Saved" ? .secondary : .red)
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
                .frame(height: 82)
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.75))
                .continuousCornerRadius(BurinCornerRadius.sm)
                .overlay(
                    RoundedRectangle(cornerRadius: BurinCornerRadius.md)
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
                .foregroundColor(.gray)

            SettingsToggle(.keepRecoveryCopies, isOn: $autoSaveService.isEnabled)

            Divider()

            HStack {
                Text(SettingsL10n.EditorSettings.saveTrigger)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                Spacer()
                Picker("", selection: $autoSaveService.saveMode) {
                    ForEach(AutoSaveService.SaveMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 320)
            }
            .disabled(!autoSaveService.isEnabled)

            if autoSaveService.saveMode != .focusLoss {
                HStack {
                    Text(SettingsL10n.EditorSettings.interval)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    Spacer()
                    Picker("", selection: $autoSaveService.interval) {
                        ForEach(AutoSaveService.Interval.allCases) { preset in
                            Text(preset.label).tag(preset)
                        }
                    }
                    .frame(maxWidth: 200)
                }
                .disabled(!autoSaveService.isEnabled)
            }
        }
        .settingsSectionCard()
        .settingsSearchAnchor(SettingsRegistry.recoveryCopies)
    }

    private func featureToggleRow(_ feature: ProfileFeature) -> some View {
        let manager = editorProfileManager
        let isEnabled = manager.isEnabled(feature)
        let hasOverride = manager.featureOverrides[feature] != nil

        return Toggle(isOn: Binding(
            get: { isEnabled },
            set: { manager.setOverride(feature, value: $0) }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(feature.rawValue)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    if hasOverride {
                        Text(SettingsL10n.EditorSettings.custom)
                            .font(.burin(BurinFontSize.micro, weight: .medium))
                            .foregroundColor(.orange)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.12))
                            .continuousCornerRadius(BurinCornerRadius.xs)
                    }
                }
                Text(feature.helpText)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.gray)
            }
        }
        .toggleStyle(.burinSwitch)
    }
}
