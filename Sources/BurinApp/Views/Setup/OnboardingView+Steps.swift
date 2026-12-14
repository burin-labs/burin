//
//  OnboardingView+Steps.swift
//  burin
//
//  Onboarding step views: welcome, import, profile, appearance, ready.
//

import BurinCore
import SwiftUI

extension OnboardingView {

    // MARK: - Step 1: Welcome

    var welcomeStep: some View {
        VStack(spacing: 24) {
            Spacer()

            Text(L10n.Onboarding.title)
                .font(.system(size: 42, weight: .bold))
                .tracking(12)
                .foregroundColor(BurinColors.accent)

            Text(L10n.Onboarding.welcomeTitle)
                .font(.burin(BurinFontSize.title))
                .foregroundColor(.secondary)

            Text(L10n.Onboarding.welcomeSubtitle)
                .font(.burin(BurinFontSize.subheadline))
                .foregroundColor(.secondary.opacity(0.7))

            Spacer()
        }
        .padding(.horizontal, 40)
    }

    // MARK: - Step 2: Import settings

    var importStep: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(L10n.Onboarding.importTitle)
                .font(.system(size: 20, weight: .semibold))
                .foregroundColor(.primary)
                .frame(maxWidth: .infinity, alignment: .center)

            Text(L10n.Onboarding.importSubtitle)
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .center)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)

            VStack(spacing: 4) {
                ForEach(detectedEditors) { editor in
                    EditorRowView(
                        editor: editor,
                        isSelected: selectedEditorId == editor.id,
                        onSelect: {
                            if selectedEditorId == editor.id {
                                selectedEditorId = nil
                                importedSettings = nil
                            } else if editor.isAvailable {
                                selectedEditorId = editor.id
                                importedSettings = importer.importSettings(from: editor.id)
                                if let settings = importedSettings {
                                    if let theme = settings.themePref { previewColorScheme = theme }
                                    if let size = settings.fontSize { previewFontSize = size }
                                    if let font = settings.fontFamily { previewFontFamily = font }
                                }
                            }
                        }
                    )
                }
            }
            .padding(.horizontal, 60)

            if let settings = importedSettings, !settings.isEmpty {
                importPreview(settings)
            } else if selectedEditorId != nil {
                Text(L10n.Onboarding.importEmpty)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary.opacity(0.6))
                    .padding(.horizontal, 60)
            }

            Spacer()
        }
        .padding(.top, 16)
    }

    private func importPreview(_ settings: ImportedSettings) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.Onboarding.importWillImport)
                .font(.burin(BurinFontSize.body, weight: .medium))
                .foregroundColor(BurinColors.accent)

            ForEach(settings.summary, id: \.self) { item in
                HStack(spacing: 6) {
                    Image(systemName: "checkmark")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.green)
                    Text(item)
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding()
        .background(BurinColors.accentWash)
        .continuousCornerRadius(BurinCornerRadius.lg)
        .padding(.horizontal, 60)
    }

    // MARK: - Step 3: Experience level

    var profileStep: some View {
        VStack(spacing: 20) {
            Text(L10n.Onboarding.profileTitle)
                .font(.system(size: 20, weight: .semibold))
                .foregroundColor(.primary)

            Text(L10n.Onboarding.profileSubtitle)
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(.secondary)

            HStack(spacing: 16) {
                profileCard(.essential)
                profileCard(.professional)
            }
            .padding(.horizontal, 40)

            Spacer()
        }
        .padding(.top, 16)
    }

    func profileCard(_ profile: EditorProfile) -> some View {
        let isSelected = selectedProfile == profile

                return Button(action: { selectedProfile = profile }, label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Image(systemName: profile == .essential ? "leaf" : "gearshape.2")
                        .font(.system(size: 18))
                        .foregroundColor(BurinColors.accent)
                    Text(profile.rawValue)
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(BurinColors.accent)
                    }
                }

                Text(profile.description)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Divider()

                featureList(for: profile)
            }
            .padding(16)
            .background(isSelected ? BurinColors.accentWash : Color(nsColor: .controlBackgroundColor))
            .continuousCornerRadius(BurinCornerRadius.xl)
            .overlay(
                RoundedRectangle(cornerRadius: BurinCornerRadius.xl, style: .continuous)
                    .stroke(isSelected ? BurinColors.accent : BurinColors.border, lineWidth: isSelected ? 2 : 1)
            )
        })
        .buttonStyle(.plain)
        .plainButtonHover()
    }

    private func featureList(for profile: EditorProfile) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(ProfileFeature.allCases, id: \.rawValue) { feature in
                HStack(spacing: 6) {
                    Image(systemName: profile.defaultValue(for: feature) ? "checkmark" : "minus")
                        .font(.burin(BurinFontSize.caption, weight: .medium))
                        .foregroundColor(profile.defaultValue(for: feature) ? .green : BurinColors.textDimmed)
                        .frame(width: 12)
                    Text(feature.rawValue)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                }
                .help(featureTooltip(for: feature))
            }
        }
    }

    private func featureTooltip(for feature: ProfileFeature) -> String {
        L10n.Onboarding.featureTooltip(feature)
    }

    // MARK: - Step 4: Appearance

    var appearanceStep: some View {
        HStack(spacing: 24) {
            appearanceControls
            codePreview
        }
        .padding(.horizontal, 32)
        .padding(.top, 16)
    }

    private var appearanceControls: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(L10n.Onboarding.appearanceTitle)
                .font(.system(size: 20, weight: .semibold))
                .foregroundColor(.primary)

            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.Onboarding.appearanceMode)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    .foregroundColor(.secondary)

                Picker("", selection: $previewColorScheme) {
                    ForEach(BurinColorScheme.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.Onboarding.colorTheme)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    .foregroundColor(.secondary)

                Picker("", selection: $previewThemePack) {
                    ForEach(BurinThemePack.allCases, id: \.self) { pack in
                        Text(pack.displayName).tag(pack)
                    }
                }
                .pickerStyle(.menu)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.Onboarding.font)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    .foregroundColor(.secondary)

                Picker("", selection: $previewFontFamily) {
                    Text(L10n.Onboarding.systemMonospaced).tag("System Monospaced")
                    Divider()
                    ForEach(themeManager.availableMonospacedFonts, id: \.self) { family in
                        Text(family).tag(family)
                    }
                }
                .pickerStyle(.menu)
            }

            fontSizeControl

            Spacer()
        }
        .frame(width: 240)
    }

    private var fontSizeControl: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.Onboarding.size(previewFontSize))
                .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                .foregroundColor(.secondary)

            HStack(spacing: 12) {
                Button(action: { previewFontSize = max(8, previewFontSize - 1) }, label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: 18))
                        .foregroundColor(previewFontSize <= 8 ? BurinColors.border : .primary)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .disabled(previewFontSize <= 8)
                .accessibilityLabel(L10n.Onboarding.decreaseFontSize)

                Slider(value: Binding(
                    get: { Double(previewFontSize) },
                    set: { previewFontSize = Int($0) }
                ), in: 8...24, step: 1)

                Button(action: { previewFontSize = min(24, previewFontSize + 1) }, label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 18))
                        .foregroundColor(previewFontSize >= 24 ? BurinColors.border : .primary)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .disabled(previewFontSize >= 24)
                .accessibilityLabel(L10n.Onboarding.increaseFontSize)
            }
        }
    }

    // MARK: - Step 5: Ready

    var readyStep: some View {
        VStack(spacing: 24) {
            Spacer()

            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 48))
                .foregroundColor(BurinColors.accent)

            Text(L10n.Onboarding.readyTitle)
                .font(.system(size: 22, weight: .semibold))

            VStack(alignment: .leading, spacing: 8) {
                summaryRow(L10n.Onboarding.summaryProfile, selectedProfile.rawValue)
                summaryRow(L10n.Onboarding.summaryTheme, previewThemePack.displayName)
                summaryRow(L10n.Onboarding.summaryAppearance, previewColorScheme.displayName)
                summaryRow(L10n.Onboarding.summaryFont, previewFontFamily)
                summaryRow(L10n.Onboarding.summarySize, "\(previewFontSize)pt")
                if let source = importedSettings?.sourceEditor {
                    summaryRow(L10n.Onboarding.summaryImportedFrom, source)
                }
            }
            .padding(16)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
            .continuousCornerRadius(BurinCornerRadius.lg)

            Text(L10n.Onboarding.settingsHint)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)

            Spacer()
        }
        .padding(.horizontal, 40)
    }

    private func summaryRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(.secondary)
                .frame(width: 120, alignment: .leading)
            Text(value)
                .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                .foregroundColor(.primary)
            Spacer()
        }
    }
}

// MARK: - Editor Row View

private struct EditorRowView: View {
    let editor: DetectedEditor
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: {
            onSelect()
        }, label: {
            HStack(spacing: 12) {
                Image(systemName: editor.icon)
                    .font(.burin(BurinFontSize.headline))
                    .frame(width: 24)
                    .foregroundColor(editor.isAvailable ? BurinColors.accent : BurinColors.borderFocused)

                Text(editor.name)
                    .font(.burin(BurinFontSize.subheadline, weight: .medium))
                    .foregroundColor(editor.isAvailable ? .primary : BurinColors.borderFocused)

                Spacer()

                if !editor.isAvailable {
                    Text(L10n.Onboarding.editorUnavailable)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.borderFocused)
                } else if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.burin(BurinFontSize.headline))
                        .foregroundColor(BurinColors.accent)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(isSelected ? BurinColors.accentWash : Color.clear)
            .continuousCornerRadius(BurinCornerRadius.lg)
            .overlay(
                RoundedRectangle(cornerRadius: BurinCornerRadius.lg, style: .continuous)
                    .stroke(isSelected ? BurinColors.accent.opacity(0.3) : BurinColors.surfaceSubtle, lineWidth: 1)
            )
        })
        .buttonStyle(.plain)
        .plainButtonHover()
        .disabled(!editor.isAvailable)
    }
}
