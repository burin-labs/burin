//
//  PrivacyInferenceChoicesView.swift
//  BurinApp
//

import BurinCore
import SwiftUI

struct PrivacyInferenceChoicesView: View {
    @ObservedObject var store: PrivacyProfileStore
    var onboarding = false
    @State private var showAdvanced = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // In Settings the section heading already asks the question.
            if onboarding {
                Text(SettingsL10n.Privacy.onboardingTitle)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
            }
            Text(onboarding ? SettingsL10n.Privacy.onboardingHelp : SettingsRow.modelRequestDestinations.help)
                .font(.burin(BurinFontSize.label))
                .foregroundStyle(.secondary)
            if !onboarding && !store.isSaved && store.persistenceError == nil {
                Text(SettingsL10n.Privacy.unsavedHelp)
                    .font(.burin(BurinFontSize.label))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("privacy-profile-unsaved")
            }

            ForEach(InferenceReach.allCases, id: \.self) { reach in
                if !onboarding || showAdvanced || reach != .hostedOpenWeight {
                    Button {
                        store.setInferenceReach(reach)
                    } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: isChosen(reach)
                                ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(BurinColors.accent)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(title(reach))
                                    .font(.burin(BurinFontSize.body, weight: .medium))
                                Text(explanation(reach))
                                    .font(.burin(BurinFontSize.label))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .plainButtonHover()
                    .accessibilityLabel(title(reach))
                    .accessibilityHint(explanation(reach))
                    .accessibilityAddTraits(isChosen(reach) ? .isSelected : [])
                }
            }

            if onboarding {
                Toggle(SettingsL10n.Privacy.advancedChoices, isOn: $showAdvanced)
                    .toggleStyle(.burinCheckbox)
            }
            if !onboarding || showAdvanced {
                Divider()

                Toggle(isOn: Binding(
                    get: { store.profile.allowTrainingDiscounts },
                    set: { store.setAllowTrainingDiscounts($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(SettingsL10n.Privacy.trainingDiscountTitle)
                            .font(.burin(BurinFontSize.body, weight: .medium))
                        Text(SettingsL10n.Privacy.trainingDiscountHelp)
                            .font(.burin(BurinFontSize.label))
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.burinSwitch)
                .disabled(!store.isSaved)
                .accessibilityHint(SettingsL10n.Privacy.trainingDiscountHelp)
            }

            if let error = store.persistenceError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.burin(BurinFontSize.label))
                    .foregroundStyle(BurinColors.danger)
                    .accessibilityIdentifier("privacy-profile-save-error")
            }
        }
    }
}

private extension PrivacyInferenceChoicesView {
    func title(_ reach: InferenceReach) -> String {
        onboarding && reach == .anyHosted ? SettingsL10n.Privacy.onlineTitle : reach.title
    }

    func explanation(_ reach: InferenceReach) -> String {
        guard onboarding else { return reach.explanation }
        switch reach {
        case .anyHosted: return SettingsL10n.Privacy.onlineHelp
        case .localOnly: return SettingsL10n.Privacy.deviceOnlyHelp
        case .hostedOpenWeight: return reach.explanation
        }
    }

    func isChosen(_ reach: InferenceReach) -> Bool {
        store.isSaved && store.profile.inferenceReach == reach
    }
}

private extension InferenceReach {
    var title: String {
        switch self {
        case .localOnly: SettingsL10n.Privacy.localOnlyTitle
        case .hostedOpenWeight: SettingsL10n.Privacy.hostedOpenWeightTitle
        case .anyHosted: SettingsL10n.Privacy.anyHostedTitle
        }
    }

    var explanation: String {
        switch self {
        case .localOnly: SettingsL10n.Privacy.localOnlyHelp
        case .hostedOpenWeight: SettingsL10n.Privacy.hostedOpenWeightHelp
        case .anyHosted: SettingsL10n.Privacy.anyHostedHelp
        }
    }
}
