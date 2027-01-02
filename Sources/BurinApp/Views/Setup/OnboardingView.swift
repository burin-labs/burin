//
//  OnboardingView.swift
//  burin
//
//  First-run guided setup: import settings, choose theme.
//  Dismissible at any step via "Quick Start".
//
//  Steps and preview are in OnboardingView+Steps.swift and OnboardingView+Preview.swift.
//

import BurinCore
import SwiftUI

struct OnboardingView: View {
    @ObservedObject var themeManager: ThemeManager
    @Environment(\.dismiss) var dismiss

    @State var step: OnboardingStep = .welcome
    @State var detectedEditors: [DetectedEditor] = []
    @State var selectedEditorId: String?
    @State var importedSettings: ImportedSettings?
    @State var previewColorScheme: BurinColorScheme = .defaultScheme
    @State var previewThemePack: BurinThemePack = .defaultPack
    @State var previewFontSize: Int = 13
    @State var previewFontFamily: String = "System Monospaced"

    let importer = SettingsImporter.shared

    enum OnboardingStep: Int, CaseIterable {
        case welcome = 0
        case importSettings = 1
        case appearance = 2
        case ready = 3
    }

    var body: some View {
        VStack(spacing: 0) {
            stepIndicator
                .padding(.top, BurinSpacing.xl)
                .padding(.bottom, BurinSpacing.lg)

            Group {
                switch step {
                case .welcome: welcomeStep
                case .importSettings: importStep
                case .appearance: appearanceStep
                case .ready: readyStep
                }
            }
            .fillFrame()
            .animation(BurinMotion.standard, value: step)

            navigationBar
        }
        .frame(width: 680, height: 520)
        .background(BurinColors.appBackground)
        .onAppear {
            detectedEditors = importer.detectInstalledEditors()
            previewColorScheme = themeManager.colorScheme
            previewThemePack = themeManager.themePack
            previewFontSize = Int(themeManager.baseFontSize)
            previewFontFamily = themeManager.editorFontFamily
        }
    }

    // MARK: - Step indicator

    var stepIndicator: some View {
        HStack(spacing: 8) {
            ForEach(OnboardingStep.allCases, id: \.rawValue) { s in
                Circle()
                    .fill(s == step ? BurinColors.accent : BurinColors.borderSubtle)
                    .frame(width: s == step ? 10 : 7, height: s == step ? 10 : 7)
                    .animation(BurinMotion.standard, value: step)
            }
        }
    }

    // MARK: - Navigation

    var navigationBar: some View {
        BurinSheetFooter(horizontalPadding: BurinSpacing.xxl) {
            if step != .ready {
                Button(L10n.Onboarding.skipSetup) {
                    completeOnboarding()
                }
                .buttonStyle(.burinStandard)
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(.secondary)
            }
        } trailing: {
            HStack(spacing: 12) {
                if step != .welcome {
                    Button(L10n.Onboarding.back) {
                        if let prev = OnboardingStep(rawValue: step.rawValue - 1) {
                            step = prev
                        }
                    }
                    .buttonStyle(.plain)
                    .plainButtonHover()
                    .font(.burin(BurinFontSize.subheadline))
                    .foregroundColor(.secondary)
                }

                if step == .ready {
                    Button(action: { applyAndComplete() }, label: {
                        HStack(spacing: 6) {
                            Text(L10n.Onboarding.getStarted)
                                .font(.burin(BurinFontSize.headline, weight: .medium))
                            Image(systemName: "arrow.right")
                                .font(.burin(BurinFontSize.bodyLarge))
                        }
                        .padding(.horizontal, BurinSpacing.xl)
                        .padding(.vertical, BurinSpacing.sm)
                    })
                    .buttonStyle(.burinPrimary)
                } else {
                    Button(action: {
                        if let next = OnboardingStep(rawValue: step.rawValue + 1) {
                            step = next
                        }
                    }, label: {
                        HStack(spacing: 6) {
                            Text(step == .welcome ? L10n.Onboarding.letsGo : L10n.Onboarding.next)
                                .font(.burin(BurinFontSize.subheadline, weight: .medium))
                            Image(systemName: "arrow.right")
                                .font(.burin(BurinFontSize.body))
                        }
                        .padding(.horizontal, BurinSpacing.lg)
                        .padding(.vertical, BurinSpacing.sm)
                    })
                    .buttonStyle(.burinPrimary)
                }
            }
        }
    }

    // MARK: - Actions

    func applyAndComplete() {
        themeManager.colorScheme = previewColorScheme
        themeManager.themePack = previewThemePack
        BurinZoom.shared[.editor] = BurinZoom.step(from: BurinFontSize.code, to: CGFloat(previewFontSize))

        // Only apply font if it's available on this system
        let available = themeManager.availableMonospacedFonts
        if previewFontFamily == "System Monospaced" || available.contains(previewFontFamily) {
            themeManager.editorFontFamily = previewFontFamily
        }

        if let settings = importedSettings {
            if let tabSize = settings.tabSize {
                FormatterService.shared.tabSize = max(1, min(8, tabSize))
            }
            if let spaces = settings.usesSpaces {
                FormatterService.shared.useSpacesForTabs = spaces
            }
        }

        completeOnboarding()
    }

    func completeOnboarding() {
        UserDefaults.standard.set(true, forKey: "burin_hasCompletedOnboarding")
        dismiss()
    }
}
