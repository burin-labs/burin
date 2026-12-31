//
//  SettingsView+Formatter.swift
//  burin
//

import SwiftUI

// MARK: - SettingsView Formatter Section

extension SettingsView {

    var formatterSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(SettingsRow.formatOnSave.section)
                .font(.system(.headline))
                .foregroundColor(BurinColors.accent)

            formatOnSaveToggle
            autoCloseBracketsToggle
            trimWhitespaceToggle

            Divider()

            indentationSettings

            Divider()

            languageFormattersSection
        }
        .settingsSectionCard()
        .onAppear { Task { await formatterService.prewarmCommandCache() } }
    }

    private var formatOnSaveToggle: some View {
        SettingsToggle(.formatOnSave, isOn: $formatterService.formatOnSave)
    }

    private var autoCloseBracketsToggle: some View {
        SettingsToggle(.autoCloseBrackets, isOn: Binding(
            get: { UserDefaults.standard.object(forKey: "burin_autoCloseBrackets") as? Bool ?? true },
            set: { UserDefaults.standard.set($0, forKey: "burin_autoCloseBrackets") }
        ))
    }

    private var trimWhitespaceToggle: some View {
        SettingsToggle(.trimTrailingWhitespace, isOn: $formatterService.trimTrailingWhitespace)
    }

    private var indentationSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(SettingsRow.indentation.title)
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                .foregroundColor(BurinColors.textMuted)

            Toggle(isOn: $formatterService.autoDetectIndentation) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(SettingsL10n.Formatter.autoDetectIndentation)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    Text(SettingsL10n.Formatter.autoDetectIndentationHelp)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.textMuted)
                }
            }
            .toggleStyle(.burinSwitch)

            HStack(spacing: 16) {
                Toggle(isOn: $formatterService.useSpacesForTabs) {
                    Text(SettingsL10n.Formatter.insertSpaces)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                }
                .toggleStyle(.burinSwitch)

                HStack(spacing: 6) {
                    Text(SettingsL10n.Formatter.tabSize)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    Picker(SettingsL10n.Formatter.tabSize, selection: $formatterService.tabSize) {
                        Text("2").tag(2)
                        Text("4").tag(4)
                        Text("8").tag(8)
                    }
                    .pickerStyle(.segmented)
                    .settingsPicker()
                }

                Spacer()
            }

            Text(SettingsRow.indentation.help)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(BurinColors.textMuted)
        }
        .settingsSearchAnchor(SettingsRow.indentation)
    }

    private var languageFormattersSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(SettingsRow.languageFormatters.title)
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                .foregroundColor(BurinColors.textMuted)

            Text(SettingsRow.languageFormatters.help)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(BurinColors.warning)

            let formatters = formatterService.availableFormatters()
            let sortedLangs = formatters.keys.sorted()

            ForEach(sortedLangs, id: \.self) { lang in
                formatterRow(lang: lang, config: formatters[lang]!)
            }

            HStack {
                Spacer()
                Button(action: { addCustomFormatter() }, label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                        Text(SettingsL10n.Formatter.addLanguage)
                    }
                })
                .buttonStyle(.burinStandard)
                .controlSize(.small)
            }
        }
        .settingsSearchAnchor(SettingsRow.languageFormatters)
    }

    func formatterRow(lang: String, config: FormatterConfig) -> some View {
        let isOverridden = formatterService.formatterConfigs[lang] != nil
        let resolvedPath = config.command.isEmpty ? nil : formatterService.cachedResolvedCommand(config.command)

        return VStack(alignment: .leading, spacing: 2) {
            formatterRowContent(lang: lang, config: config, isOverridden: isOverridden, resolvedPath: resolvedPath)
            formatterRowSubtitle(config: config, resolvedPath: resolvedPath)
        }
        .padding(.vertical, 2)
    }

    private func formatterRowContent(lang: String, config: FormatterConfig, isOverridden: Bool, resolvedPath: String?) -> some View {
        HStack(spacing: 8) {
            Toggle("", isOn: Binding(
                get: { config.isEnabled },
                set: { newValue in
                    var updated = config
                    updated.isEnabled = newValue
                    formatterService.formatterConfigs[lang] = updated
                }
            ))
            .toggleStyle(.burinSwitch)
            .controlSize(.mini)
            .labelsHidden()
            .fixedSize()

            Text(lang)
                .font(.burin(BurinFontSize.body, weight: .medium))
                .frame(width: 120, alignment: .leading)

            TextField("command", text: Binding(
                get: { config.command },
                set: { newValue in
                    var updated = config
                    updated.command = newValue
                    formatterService.formatterConfigs[lang] = updated
                }
            ))
            .textFieldStyle(.burin)
            .font(.burin(BurinFontSize.body, design: .monospaced))
            .frame(width: 120)

            TextField("args", text: Binding(
                get: { config.arguments.joined(separator: " ") },
                set: { newValue in
                    var updated = config
                    updated.arguments = newValue.split(separator: " ").map(String.init)
                    formatterService.formatterConfigs[lang] = updated
                }
            ))
            .textFieldStyle(.burin)
            .font(.burin(BurinFontSize.body, design: .monospaced))
            .frame(width: 120)

            formatterStatusIndicator(config: config, resolvedPath: resolvedPath)

            if isOverridden {
                Button(action: {
                    formatterService.formatterConfigs.removeValue(forKey: lang)
                                }, label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(BurinColors.textMuted)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(SettingsL10n.Formatter.resetToDefault)
                .accessibilityLabel(SettingsL10n.Formatter.resetToDefault)
            }
        }
    }

    @ViewBuilder
    private func formatterStatusIndicator(config: FormatterConfig, resolvedPath: String?) -> some View {
        if !config.isEnabled {
            Text(SettingsL10n.Formatter.off)
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(BurinColors.textMuted)
        } else if let path = resolvedPath {
            Image(systemName: "checkmark.circle.fill")
                .font(.burin(BurinFontSize.label))
                .foregroundColor(BurinColors.success)
                .help(SettingsL10n.Formatter.found(path))
                .accessibilityLabel(SettingsL10n.Formatter.found(path))
        } else if !config.command.isEmpty {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.burin(BurinFontSize.label))
                .foregroundColor(BurinColors.warning)
                .help(SettingsL10n.Formatter.notFoundOnPath(config.command))
                .accessibilityLabel(SettingsL10n.Formatter.notFoundOnPath(config.command))
        }
    }

    @ViewBuilder
    private func formatterRowSubtitle(config: FormatterConfig, resolvedPath: String?) -> some View {
        if config.isEnabled, !config.command.isEmpty {
            if let path = resolvedPath {
                Text(path)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.textMuted)
                    .textSelection(.enabled)
                    .padding(.leading, 56)
            } else {
                Text(SettingsL10n.Formatter.notFound(config.command))
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.warning)
                    .padding(.leading, 56)
            }
        }
    }

    func addCustomFormatter() {
        let lang = "custom"
        var suffix = ""
        var counter = 1
        while formatterService.availableFormatters()[lang + suffix] != nil {
            counter += 1
            suffix = "\(counter)"
        }
        formatterService.formatterConfigs[lang + suffix] = FormatterConfig(command: "", arguments: [], isEnabled: false)
    }
}
