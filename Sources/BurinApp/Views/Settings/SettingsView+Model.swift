//
//  SettingsView+Model.swift
//  BurinApp
//
//  Settings adopts the same catalog-backed picker as chat and agent mode.
//

import BurinCore
import SwiftUI

extension SettingsView {
    var modelSection: some View {
        Section {
            providerPicker
            mlxSetupHelp
            dataHandlingNotice

            CatalogModelPickerContent(
                modelRegistry: modelRegistry,
                showsCatalog: true,
                scrollsContent: false
            )
            .frame(minHeight: 320)

            VStack(alignment: .leading, spacing: 4) {
                Text(SettingsL10n.Model.changingModelHint)
                Text(SettingsL10n.Model.modelScopeHint)
            }
            .font(.burin(BurinFontSize.label))
            .foregroundColor(BurinColors.textMuted)

            if let error = modelRegistry.selectionPersistenceError {
                Label(
                    SettingsL10n.Model.modelSelectionSaveFailed(error),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.burin(BurinFontSize.label))
                .foregroundColor(BurinColors.warning)
                .accessibilityIdentifier("model-selection-save-error")
            }
        } header: {
            SettingsSectionHeader(SettingsL10n.Model.llmModel, anchor: .setting(SettingsRegistry.llmModel))
        }
    }

    private var providerPicker: some View {
        HStack(spacing: 8) {
            Image(systemName: modelRegistry.selectedProvider.iconName)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(BurinColors.textMuted)
            Text(SettingsL10n.Model.provider)
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                .foregroundColor(BurinColors.textMuted)

            Spacer()

            Picker(SettingsL10n.Model.provider, selection: Binding(
                get: { modelRegistry.selectedProvider },
                set: { modelRegistry.selectProvider($0) }
            )) {
                ForEach(modelRegistry.modelProviders, id: \.self) { provider in
                    Label(provider.rawValue, systemImage: provider.iconName).tag(provider)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .accessibilityIdentifier("model-provider-picker")
            .accessibilityLabel(SettingsL10n.Model.modelProvider)
            .accessibilityValue(modelRegistry.selectedProvider.rawValue)
        }
    }

    /// What happens to a person's prompts, said once, next to the choice that
    /// determines it.
    ///
    /// Two claims are kept apart deliberately. Burin Labs' own commitment is
    /// unconditional and always shown. What the provider does is that
    /// provider's published answer, read from the Harn catalog and quoted
    /// rather than reworded, with the source so a person can check it. When
    /// the catalog has never researched a provider that is said plainly, so
    /// silence is never read as reassurance.
    @ViewBuilder
    private var dataHandlingNotice: some View {
        let providerName = modelRegistry.selectedProvider.rawValue
        let handling = ProviderRegistry.shared
            .provider(named: modelRegistry.selectedProvider.harnName)?
            .dataHandling
        let preview = dataControlsPreview
        let postureIsKnown = !dataControlsProfileUnreadable && preview?.dataPosture != nil
        let routeDefault = preview?.dataControlsOutcome == nil ? nil : preview?.trainingDefault

        VStack(alignment: .leading, spacing: 6) {
            Text(SettingsL10n.Model.dataHandlingTitle)
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                .foregroundColor(BurinColors.textMuted)

            Text(SettingsL10n.Model.dataHandlingBurinPromise)
            // Anything that is wrong stays in view; the normal posture is a detail.
            if !postureIsKnown { postureText(preview) }
            if preview?.dataControlsRefusal == .trainingWithoutControl {
                Text(SettingsL10n.Model.dataHandlingPostureRefuses)
                    .foregroundColor(BurinColors.warning)
            }

            // The selected route's own answer when Harn resolved it: a model
            // row can declare the opposite of its provider.
            if let routeDefault {
                Text(routeTrainingLine(modelRegistry.selectedModel.id, routeDefault))
                    .accessibilityIdentifier("data-controls-route")
            } else if let handling {
                Text(providerTrainingLine(providerName, handling.trainingDefault))
            } else {
                Text(SettingsL10n.Model.dataHandlingUnresearched(providerName))
            }

            if postureIsKnown || handling != nil {
                DisclosureGroup("Details") {
                    VStack(alignment: .leading, spacing: 6) {
                        if postureIsKnown { postureText(preview) }
                        if let note = routeDefault == nil ? handling?.note : preview?.dataControlsNote {
                            Text(CatalogCopyL10n.text(note))
                        }
                        if let handling {
                            Text(SettingsL10n.Model.dataHandlingCheckedOn(handling.checkedOn))
                            if let source = handling.sources.first, let url = URL(string: source) {
                                Link(SettingsL10n.Model.dataHandlingSourceLink, destination: url)
                                    .accessibilityIdentifier("provider-data-handling-source")
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, BurinSpacing.xs)
                }
                .accessibilityIdentifier("provider-data-handling-details")
            }
        }
        .font(.burin(BurinFontSize.label))
        .foregroundColor(.secondary)
        .accessibilityIdentifier("provider-data-handling")
        .accessibilityElement(children: .contain)
        .task(id: dataControlsRouteKey) { await refreshDataControlsPreview() }
    }

    private func postureText(_ preview: HarnInferenceAdmissionSnapshot?) -> some View {
        Text(dataPostureLine(preview))
            .accessibilityIdentifier("data-controls-posture")
    }

    /// The route plus the privacy choices, so a saved or damaged profile
    /// re-reads the posture without a model change.
    private var dataControlsRouteKey: DataControlsPreviewKey {
        DataControlsPreviewKey(
            route: "\(modelRegistry.selectedModel.provider.harnName)/\(modelRegistry.selectedModel.id)",
            privacy: privacyStore.profile, privacySaved: privacyStore.isSaved,
            privacyError: privacyStore.persistenceError
        )
    }

    /// Ask Harn which posture the selected route's requests carry. Burin never
    /// restates the posture; an unread preview says so instead of guessing.
    @MainActor
    func refreshDataControlsPreview() async {
        let key = dataControlsRouteKey
        dataControlsPreview = nil
        dataControlsProfileUnreadable = false
        // The same read inference makes: a damaged profile stops launch, so it
        // must not be previewed as the local-only default.
        guard let privacy = try? PrivacyProfile.loadValidated() else {
            dataControlsProfileUnreadable = true
            return
        }
        let resolution = HarnLLMEnvironment.admissionContext(
            privacy: privacy, providerName: modelRegistry.selectedModel.provider.harnName,
            modelName: modelRegistry.selectedModel.id
        )
        let snapshot = try? await HarnInferenceAdmissionClient().preview(
            provider: resolution.route.runtimeProvider, model: resolution.route.modelID,
            privacy: privacy, environment: resolution.environment,
            directory: FileManager.default.homeDirectoryForCurrentUser.path
        )
        guard key == dataControlsRouteKey else { return }
        dataControlsPreview = snapshot
    }

    private func dataPostureLine(_ preview: HarnInferenceAdmissionSnapshot?) -> String {
        if dataControlsProfileUnreadable { return SettingsL10n.Model.dataHandlingPostureUnreadable }
        switch preview?.dataPosture {
        case .some(.strictestAvailable): return SettingsL10n.Model.dataHandlingPostureStrictest
        case .some(.default): return SettingsL10n.Model.dataHandlingPostureDefault
        case .none: return SettingsL10n.Model.dataHandlingPostureUnread
        }
    }

    private func routeTrainingLine(_ model: String, _ trainingDefault: String) -> String {
        switch trainingDefault {
        case "trains": return SettingsL10n.Model.dataHandlingRouteTrains(model)
        case "does_not_train": return SettingsL10n.Model.dataHandlingRouteDoesNotTrain(model)
        default: return SettingsL10n.Model.dataHandlingRouteUnspecified(model)
        }
    }

    private func providerTrainingLine(_ provider: String, _ trainingDefault: String) -> String {
        switch trainingDefault {
        case "trains": return SettingsL10n.Model.dataHandlingTrains(provider)
        case "does_not_train": return SettingsL10n.Model.dataHandlingDoesNotTrain(provider)
        default: return SettingsL10n.Model.dataHandlingUnspecified(provider)
        }
    }

    @ViewBuilder
    private var mlxSetupHelp: some View {
        if modelRegistry.selectedProvider == .mlx {
            VStack(alignment: .leading, spacing: 6) {
                Text(SettingsL10n.Model.mlxInstallHint)
                Text(SettingsL10n.Model.mlxStartHint)
            }
            .font(.burin(BurinFontSize.label))
            .foregroundColor(.secondary)
            .padding(.leading, 28)
            .padding(.top, 2)
        }
    }
}

struct DataControlsPreviewKey: Equatable {
    let route: String
    let privacy: PrivacyProfile
    let privacySaved: Bool
    let privacyError: String?
}
