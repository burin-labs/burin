//
//  HarnSkillsSection.swift
//  burin
//
//  Tools-tab settings section that surfaces `harn skill list` +
//  `harn skill install` without making the user drop into a
//  terminal. Reads the layered resolver's view (bundle + global +
//  project + install cache) so authors of external skill packages
//  can see which entries are actually reachable to the agent and
//  what's being shadowed by overrides.
//

import BurinCore
import SwiftUI

struct HarnSkillsSection: View {
    @StateObject private var store = HarnSkillsStore()
    @State private var installSpec: String = ""
    @State private var installName: String = ""
    @State private var installTag: String = ""
    @State private var installError: String?
    @State private var isInstalling: Bool = false
    @State private var showShadowed: Bool = false

    let projectRoot: String

    var body: some View {
        Section {
            installRow
            if let installError {
                errorBanner(installError)
            }
            skillsList
        } header: {
            SettingsSectionHeader(SettingsRow.harnSkills.title, anchor: .row(.harnSkills)) {
                Toggle(SettingsL10n.Skills.showShadowed, isOn: $showShadowed)
                    .toggleStyle(.burinCheckbox)
                    .font(.burin(BurinFontSize.label))
                Button(SettingsL10n.Skills.refresh) {
                    store.refresh(projectRoot: projectRoot, includeShadowed: showShadowed)
                }
            }
            .onAppear { store.refresh(projectRoot: projectRoot, includeShadowed: showShadowed) }
            .onChange(of: showShadowed) { _, newValue in
                store.refresh(projectRoot: projectRoot, includeShadowed: newValue)
            }
        }
    }

    private var installRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(SettingsL10n.Skills.installSkillBundle)
                .font(.burin(BurinFontSize.body, weight: .semibold))
                .foregroundColor(BurinColors.textMuted)
            HStack(spacing: 6) {
                TextField(
                    SettingsL10n.Skills.installSpecPlaceholder, text: $installSpec,
                    prompt: Text(SettingsL10n.Skills.installSpecPlaceholder).foregroundStyle(.secondary)
                )
                    .textFieldStyle(.burin)
                    .font(.burin(BurinFontSize.body))
                TextField(
                    SettingsL10n.Skills.namePlaceholder, text: $installName,
                    prompt: Text(SettingsL10n.Skills.namePlaceholder).foregroundStyle(.secondary)
                )
                    .textFieldStyle(.burin)
                    .frame(maxWidth: 110)
                TextField(
                    SettingsL10n.Skills.tagPlaceholder, text: $installTag,
                    prompt: Text(SettingsL10n.Skills.tagPlaceholder).foregroundStyle(.secondary)
                )
                    .textFieldStyle(.burin)
                    .frame(maxWidth: 90)
                Button(isInstalling ? SettingsL10n.Skills.installing : SettingsL10n.Skills.install) { install() }
                    .disabled(installSpec.trimmingCharacters(in: .whitespaces).isEmpty || isInstalling)
            }
            Text(SettingsL10n.Skills.installCacheHelp)
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(BurinColors.textMuted)
        }
    }

    private func errorBanner(_ message: String) -> some View {
        Text(message)
            .font(.burin(BurinFontSize.caption))
            .foregroundColor(BurinColors.danger.opacity(0.85))
            .padding(6)
            .background(BurinColors.danger.opacity(0.08))
            .continuousCornerRadius(BurinCornerRadius.sm)
    }

    @ViewBuilder
    private var skillsList: some View {
        if let loadError = store.loadError {
            errorBanner(loadError)
        } else if store.skills.isEmpty {
            Text(SettingsL10n.Skills.noSkillsResolved)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(BurinColors.textMuted)
        } else {
            ForEach(store.skills) { skill in
                HarnSkillRow(skill: skill)
            }
        }
    }

    private func install() {
        let trimmed = installSpec.trimmingCharacters(in: .whitespaces)
        let name = installName.trimmingCharacters(in: .whitespaces)
        let tag = installTag.trimmingCharacters(in: .whitespaces)
        let root = projectRoot

        isInstalling = true
        installError = nil

        Task {
            let errorMessage = await Task.detached { () -> String? in
                do {
                    _ = try HarnSkillsCLI.shared.install(
                        spec: trimmed,
                        name: name.isEmpty ? nil : name,
                        tag: tag.isEmpty ? nil : tag,
                        projectRoot: root
                    )
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value

            isInstalling = false
            if let errorMessage {
                installError = errorMessage
            } else {
                installSpec = ""
                installName = ""
                installTag = ""
                store.refresh(projectRoot: projectRoot, includeShadowed: showShadowed)
            }
        }
    }
}

private struct HarnSkillRow: View {
    let skill: HarnSkillInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(skill.skillID)
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                    .foregroundColor(.primary)
                Text(skill.layer)
                    .font(.burin(BurinFontSize.caption))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(BurinColors.accent.opacity(0.08))
                    .continuousCornerRadius(BurinCornerRadius.sm)
                    .foregroundColor(BurinColors.accent)
                if skill.shadowed {
                    Text(SettingsL10n.Skills.shadowed)
                        .font(.burin(BurinFontSize.caption))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(BurinColors.warning.opacity(0.12))
                        .continuousCornerRadius(BurinCornerRadius.sm)
                        .foregroundColor(BurinColors.warning)
                }
                Spacer()
            }
            if !skill.description.isEmpty {
                Text(skill.description)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.textMuted)
                    .lineLimit(2)
            }
            Text(skill.origin)
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(BurinColors.textMuted.opacity(0.6))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.vertical, 3)
    }
}

@MainActor
private final class HarnSkillsStore: ObservableObject {
    @Published var skills: [HarnSkillInfo] = []
    @Published var loadError: String?

    func refresh(projectRoot: String, includeShadowed: Bool) {
        let root = projectRoot.isEmpty ? nil : projectRoot
        Task {
            let outcome = await Task.detached { () -> (skills: [HarnSkillInfo], errorMessage: String?) in
                do {
                    let skills = try HarnSkillsCLI.shared.resolved(
                        projectRoot: root,
                        includeShadowed: includeShadowed
                    )
                    return (skills, nil)
                } catch {
                    return ([], error.localizedDescription)
                }
            }.value

            if let errorMessage = outcome.errorMessage {
                skills = []
                loadError = errorMessage
            } else {
                skills = outcome.skills
                loadError = nil
            }
        }
    }
}
