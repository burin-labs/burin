//
//  SettingsSearchCorpus.swift
//  BurinApp
//
//  Host-localized searchable corpus over SettingsRegistry.
//  Matching stays on-device; nothing is sent to a remote model.
//

import BurinCore
import Foundation

enum SettingsSearchCorpus {
    /// Registry descriptors enriched with localized titles, help, synonyms, and
    /// option labels from the Settings string tables.
    static func descriptors() -> [SettingDescriptor] {
        SettingsRegistry.all.map { descriptor in
            enrich(descriptor.enrichingSearchText(
                title: CatalogCopyL10n.text(descriptor.title),
                section: CatalogCopyL10n.text(descriptor.section),
                help: CatalogCopyL10n.text(descriptor.help),
                synonyms: [descriptor.title, descriptor.section, descriptor.help]
            ))
        }
    }

    /// Registry settings plus every catalog row the Settings window shows.
    static func makeIndex() -> SettingsSearchIndex {
        SettingsSearchIndex(descriptors: descriptors(), additionalItems: SettingsRow.allCases.map(\.searchItem))
    }

    static func breadcrumb(for hit: SettingsSearchHit) -> String {
        let page = SettingsView.SettingsTab(rowID: hit.rowID, category: hit.item.category).title
        // A row without a heading carries its category's name, which the page name covers.
        guard hit.item.section != hit.item.category.displayName else { return page }
        let section = CatalogCopyL10n.text(hit.item.section)
        return section.isEmpty || section == page ? page : "\(page) › \(section)"
    }

    private static func enrich(_ descriptor: SettingDescriptor) -> SettingDescriptor {
        if descriptor.key == SettingsRegistry.recoveryCopies.key {
            return descriptor.enrichingSearchText(
                title: SettingsL10n.EditorSettings.recoveryCopies,
                help: SettingsL10n.EditorSettings.recoveryCopiesHelp,
                valueLabels: AutoSaveService.SaveMode.allCases.map(\.label)
            )
        }
        if let appearance = enrichAppearance(descriptor) { return appearance }
        if let agent = enrichAgent(descriptor) { return agent }
        if let telemetry = enrichTelemetry(descriptor) { return telemetry }
        return descriptor
    }

    private static func enrichAppearance(_ descriptor: SettingDescriptor) -> SettingDescriptor? {
        switch descriptor.key {
        case SettingsRegistry.colorScheme.key:
            return descriptor.enrichingSearchText(
                title: stripTrailingColon(SettingsL10n.AppearanceSettings.appearanceMode),
                synonyms: [
                    SettingsL10n.AppearanceSettings.appearance,
                    String(localized: "theme"),
                    String(localized: "appearance")
                ],
                valueLabels: BurinColorScheme.allCases.map(\.displayName)
            )
        case SettingsRegistry.themePack.key:
            return descriptor.enrichingSearchText(
                title: stripTrailingColon(SettingsL10n.AppearanceSettings.colorTheme),
                synonyms: [SettingsL10n.AppearanceSettings.appearance]
            )
        case SettingsRegistry.terminalTheme.key:
            return descriptor.enrichingSearchText(
                title: stripTrailingColon(SettingsL10n.AppearanceSettings.terminalTheme),
                valueLabels: [
                    SettingsL10n.AppearanceSettings.followEditor,
                    SettingsL10n.AppearanceSettings.alwaysDark,
                    SettingsL10n.AppearanceSettings.alwaysLight
                ]
            )
        case SettingsRegistry.sessionTranscriptFormat.key:
            return descriptor.enrichingSearchText(
                title: stripTrailingColon(SettingsL10n.AppearanceSettings.sessionTranscriptFormat),
                help: L10n.AgentSessions.renderModeHelp,
                valueLabels: AgentSessionsPane.RenderMode.allCases.map(\.title)
            )
        case SettingsRegistry.font.key:
            return descriptor.enrichingSearchText(
                title: SettingsL10n.AppearanceSettings.font,
                synonyms: [
                    stripTrailingColon(SettingsL10n.AppearanceSettings.editorFont),
                    stripTrailingColon(SettingsL10n.AppearanceSettings.uiFont)
                ]
            )
        case SettingsRegistry.llmModel.key:
            return descriptor.enrichingSearchText(
                title: SettingsL10n.Model.llmModel,
                synonyms: [
                    SettingsL10n.Model.provider,
                    SettingsL10n.Model.modelProvider,
                    String(localized: "model"),
                    "LLM"
                ]
            )
        default:
            return nil
        }
    }

    private static func enrichAgent(_ descriptor: SettingDescriptor) -> SettingDescriptor? {
        switch descriptor.key {
        case SettingsRegistry.agentModeEnabled.key:
            return descriptor.enrichingSearchText(
                title: SettingsL10n.Agent.agentFirstMode,
                help: SettingsL10n.Agent.agentFirstModeHelp,
                synonyms: [
                    String(localized: "agent follow"),
                    String(localized: "agent first")
                ]
            )
        case SettingsRegistry.enableWebTools.key:
            return descriptor.enrichingSearchText(
                title: SettingsL10n.Agent.enableWebTools,
                help: SettingsL10n.Agent.enableWebToolsHelp
            )
        case SettingsRegistry.ambientAdvisor.key:
            return descriptor.enrichingSearchText(
                title: SettingsL10n.Agent.ambientAdvisor,
                help: SettingsL10n.Agent.ambientAdvisorHelp
            )
        case SettingsRegistry.defaultWorkspaceMountMode.key:
            return descriptor.enrichingSearchText(
                title: SettingsL10n.Agent.defaultMountMode,
                help: SettingsL10n.Agent.defaultMountModeHelp,
                synonyms: [
                    String(localized: "mount permissions"),
                    String(localized: "mount mode")
                ],
                valueLabels: MountMode.allCases.map(\.displayName)
            )
        default:
            return nil
        }
    }

    private static func enrichTelemetry(
        _ descriptor: SettingDescriptor
    ) -> SettingDescriptor? {
        switch descriptor.key {
        case SettingsRegistry.crashReporting.key:
            return descriptor.enrichingSearchText(
                synonyms: [
                    String(localized: "crash reports"),
                    String(localized: "error reporting")
                ]
            )
        case SettingsRegistry.notificationsEnabled.key:
            return descriptor.enrichingSearchText(
                title: SettingsL10n.Notifications.enabled
            )
        default:
            return nil
        }
    }

    private static func stripTrailingColon(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: ":").union(.whitespaces))
    }
}
