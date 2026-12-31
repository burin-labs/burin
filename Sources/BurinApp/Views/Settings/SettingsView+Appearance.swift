//
//  SettingsView+Appearance.swift
//  burin
//
//  Settings sections: theme, accent color, font size, and font weight.
//

import AppKit
import BurinCore
import SwiftUI
import UniformTypeIdentifiers

extension SettingsView {

    // MARK: - Appearance

    @ViewBuilder
    var appearanceSection: some View {
        Section {
            SettingsControlRow(SettingsL10n.AppearanceSettings.appearanceMode) {
                Picker("Appearance mode", selection: $themeManager.colorScheme) {
                    ForEach(BurinColorScheme.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .settingsPicker()
            }
            .settingsSearchAnchor(SettingsRegistry.colorScheme)

            SettingsControlRow(SettingsL10n.AppearanceSettings.colorTheme) {
                Picker("Color theme", selection: $themeManager.themePack) {
                    ForEach(BurinThemePack.allCases, id: \.self) { pack in
                        Text(pack.displayName).tag(pack)
                    }
                }
                .pickerStyle(.menu)
                .settingsPicker()
            }
            .settingsSearchAnchor(SettingsRegistry.themePack)

            SettingsControlRow(SettingsL10n.AppearanceSettings.terminalTheme) {
                Picker("Terminal theme", selection: Binding(
                    get: { UserDefaults.standard.string(forKey: "burin_terminalTheme") ?? "followEditor" },
                    set: { UserDefaults.standard.set($0, forKey: "burin_terminalTheme") }
                )) {
                    Text(SettingsL10n.AppearanceSettings.followEditor).tag("followEditor")
                    Text(SettingsL10n.AppearanceSettings.alwaysDark).tag("alwaysDark")
                    Text(SettingsL10n.AppearanceSettings.alwaysLight).tag("alwaysLight")
                }
                .pickerStyle(.segmented)
                .settingsPicker()
            }
            .settingsSearchAnchor(SettingsRegistry.terminalTheme)

            SettingsControlRow(SettingsL10n.AppearanceSettings.sessionTranscriptFormat) {
                Picker(L10n.AgentSessions.renderModeLabel, selection: $sessionTranscriptFormat) {
                    ForEach(AgentSessionsPane.RenderMode.allCases, id: \.self) { format in
                        Text(format.title).tag(format)
                    }
                }
                .pickerStyle(.segmented)
                .settingsPicker()
                .help(L10n.AgentSessions.renderModeHelp)
            }
            .settingsSearchAnchor(SettingsRegistry.sessionTranscriptFormat)

            SettingsControlRow(SettingsRow.statusLineDetail.title) {
                StatusLineDetailPicker(store: StatusLineDetailStore.shared)
                    .settingsPicker()
            }
            .settingsSearchAnchor(SettingsRow.statusLineDetail)
        } header: {
            SettingsSectionHeader(SettingsL10n.AppearanceSettings.appearance)
        }

        Section {
            SettingsControlRow(SettingsRow.fileTreePosition.title) {
                Picker(SettingsRow.fileTreePosition.title, selection: $layoutPreference.fileTreePosition) {
                    Text(SettingsL10n.AppearanceSettings.left).tag(PanelPosition.left)
                    Text(SettingsL10n.AppearanceSettings.right).tag(PanelPosition.right)
                }
                .pickerStyle(.segmented)
                .settingsPicker()
            }
            .settingsSearchAnchor(SettingsRow.fileTreePosition)
            .onChange(of: layoutPreference.fileTreePosition) {
                layoutPreference.save()
            }

            SettingsControlRow(SettingsRow.aiPanelPosition.title) {
                Picker(SettingsRow.aiPanelPosition.title, selection: $layoutPreference.llmPanelPosition) {
                    Text(SettingsL10n.AppearanceSettings.left).tag(PanelPosition.left)
                    Text(SettingsL10n.AppearanceSettings.right).tag(PanelPosition.right)
                }
                .pickerStyle(.segmented)
                .settingsPicker()
            }
            .settingsSearchAnchor(SettingsRow.aiPanelPosition)
            .onChange(of: layoutPreference.llmPanelPosition) {
                layoutPreference.save()
            }
        } header: {
            SettingsSectionHeader(SettingsRow.fileTreePosition.section)
        }
    }

    // MARK: - Custom themes (import / export / community)

    var customThemesSection: some View {
        Section {
            if let error = themeIOErrorMessage {
                Text(error)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.danger)
            }

            let records = themeManager.loadedThemeRecords
            if records.isEmpty {
                Text(SettingsL10n.AppearanceSettings.noCustomThemes)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(BurinColors.textMuted)
                    .padding(.vertical, 6)
            } else {
                ForEach(records, id: \.id) { record in
                    importedThemeRow(record)
                }
            }
        } header: {
            SettingsSectionHeader(SettingsRow.customThemes.title, help: SettingsRow.customThemes.help, anchor: .row(.customThemes)) {
                Button(SettingsL10n.AppearanceSettings.importTheme) { presentImportThemePanel() }
                Button(SettingsL10n.AppearanceSettings.exportTheme) { presentExportThemePanel() }
            }
        }
    }

    @ViewBuilder
    private func importedThemeRow(_ record: LoadedThemeRecord) -> some View {
        let isActive = themeManager.selectedExtensionThemeId == record.id
        let isUserImported: Bool = {
            if case .imported = record.source { return true } else { return false }
        }()
        HStack(spacing: 8) {
            Circle()
                .fill(record.isDark ? BurinColors.textMuted : BurinColors.warning)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.displayName)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                HStack(spacing: 4) {
                    Text(record.id)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(BurinColors.textMuted)
                    Text(isUserImported ? "imported" : "bundled")
                        .font(.burin(BurinFontSize.micro, weight: .bold))
                        .foregroundColor(BurinColors.textMuted)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(BurinColors.textMuted.opacity(0.15))
                        .continuousCornerRadius(BurinCornerRadius.xs)
                }
            }
            Spacer()
            if isActive {
                Text(SettingsL10n.AppearanceSettings.activeBadge)
                    .font(.burin(BurinFontSize.caption, weight: .medium))
                    .foregroundColor(BurinColors.success)
            }
            Button(isActive
                ? SettingsL10n.AppearanceSettings.deactivate
                : SettingsL10n.AppearanceSettings.apply) {
                themeManager.selectExtensionTheme(isActive ? nil : record.id)
            }
            .buttonStyle(.borderless)
            .foregroundColor(BurinColors.accent)

            if isUserImported {
                Button(role: .destructive) {
                    themeManager.unloadExtensionTheme(id: record.id)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help(SettingsL10n.AppearanceSettings.removeTheme)
            }
        }
        .padding(.vertical, 4)
    }

    private func presentImportThemePanel() {
        let panel = NSOpenPanel()
        panel.title = SettingsL10n.AppearanceSettings.importTheme
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let id = try themeManager.importTheme(from: url)
            themeManager.selectExtensionTheme(id)
            themeIOErrorMessage = nil
        } catch {
            themeIOErrorMessage = error.localizedDescription
        }
    }

    private func presentExportThemePanel() {
        let panel = NSSavePanel()
        panel.title = SettingsL10n.AppearanceSettings.exportTheme
        panel.allowedContentTypes = [.json]
        let proposed = currentExportFilename()
        panel.nameFieldStringValue = proposed
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let metadata = ThemeExportMetadata(
            id: themeManager.selectedExtensionThemeId,
            name: currentExportThemeName()
        )
        do {
            try themeManager.exportCurrentTheme(to: url, metadata: metadata)
            themeIOErrorMessage = nil
        } catch {
            themeIOErrorMessage = error.localizedDescription
        }
    }

    private func currentExportFilename() -> String {
        let base = (currentExportThemeName() ?? "burin-theme")
            .lowercased()
            .replacingOccurrences(of: " ", with: "-")
        let safe = ThemeManager.sanitizedThemeID(base) ?? "burin-theme"
        return "\(safe).json"
    }

    private func currentExportThemeName() -> String? {
        if let id = themeManager.selectedExtensionThemeId,
           let record = themeManager.loadedThemeRecords.first(where: { $0.id == id }) {
            return record.displayName
        }
        switch themeManager.colorScheme {
        case .light: return "\(themeManager.themePack.displayName) Light"
        case .dark: return "\(themeManager.themePack.displayName) Dark"
        case .system: return "\(themeManager.themePack.displayName) (System)"
        }
    }

    // MARK: - Font

    var fontSection: some View {
        Section {
            // Editor font family
            SettingsControlRow(SettingsL10n.AppearanceSettings.editorFont) {
                Picker(SettingsL10n.AppearanceSettings.editorFont, selection: $themeManager.editorFontFamily) {
                    Text(SettingsL10n.AppearanceSettings.systemMonospaced).tag("System Monospaced")
                    if FontManager.shared.isNerdFontAvailable {
                        Text(SettingsL10n.AppearanceSettings.jetBrainsNerd).tag(FontManager.nerdFontDisplayName)
                    }
                    Divider()
                    ForEach(themeManager.availableMonospacedFonts, id: \.self) { family in
                        Text(family).tag(family)
                    }
                }
                .pickerStyle(.menu)
                .settingsPicker()
            }
            .settingsSearchAnchor(SettingsRegistry.font)

            // UI font family
            SettingsControlRow(SettingsL10n.AppearanceSettings.uiFont) {
                Picker(SettingsL10n.AppearanceSettings.uiFont, selection: $themeManager.uiFontFamily) {
                    Text(SettingsL10n.AppearanceSettings.systemMonospaced).tag("System Monospaced")
                    if FontManager.shared.isNerdFontAvailable {
                        Text(SettingsL10n.AppearanceSettings.jetBrainsNerd).tag(FontManager.nerdFontDisplayName)
                    }
                    Divider()
                    ForEach(themeManager.availableMonospacedFonts, id: \.self) { family in
                        Text(family).tag(family)
                    }
                }
                .pickerStyle(.menu)
                .settingsPicker()
            }

            // Editor font size
            SettingsControlRow(SettingsRow.editorFontSize.title) {
                Button(action: { themeManager.editorFontSizeAdjustment -= 1 }, label: {
                    Image(systemName: "minus.circle.fill").font(.burin(BurinFontSize.title))
                })
                .buttonStyle(PlainButtonStyle())

                Text("\(Int(themeManager.baseFontSize))pt")
                    .frame(width: 50, alignment: .center)
                    .font(.burin(BurinFontSize.body))

                Button(action: { themeManager.editorFontSizeAdjustment += 1 }, label: {
                    Image(systemName: "plus.circle.fill").font(.burin(BurinFontSize.title))
                })
                .buttonStyle(PlainButtonStyle())
            }
            .settingsSearchAnchor(SettingsRow.editorFontSize)

            // Preview
            Text(SettingsL10n.AppearanceSettings.fontPreview)
                .font(Font(themeManager.editorNSFont))
                .foregroundColor(BurinColors.textMuted)
                .padding(8)
                .background(BurinColors.surfaceSubtle)
                .continuousCornerRadius(BurinCornerRadius.sm)
        } header: {
            SettingsSectionHeader(SettingsL10n.AppearanceSettings.font)
        }
    }

}
