//
//  Strings+Onboarding.swift
//  burin
//
//  Localized copy for the first-run onboarding flow.
//

import Foundation

extension L10n {
    enum Onboarding {
        static let skipSetup = String(localized: "Skip setup")
        static let back = String(localized: "Back")
        static let getStarted = String(localized: "Get started")
        static let letsGo = String(localized: "Let's go")
        static let next = String(localized: "Next")

        static let title = String(localized: "BURIN")
        static let welcomeTitle = String(localized: "Welcome to your new code editor")
        static let welcomeSubtitle = String(localized: "Let's get you set up in under a minute.")

        static let importTitle = String(localized: "Import your settings")
        static let importSubtitle = String(localized: "We found these editors on your system. Select one to import your theme, font, and tab preferences.")
        static let importWillImport = String(localized: "Will import:")
        static let importEmpty = String(localized: "No importable settings found for this editor.")
        static let editorUnavailable = String(localized: "Not found")

        static let profileTitle = String(localized: "Choose your experience")
        static let profileSubtitle = String(localized: "You can change this anytime in Settings > Editor.")
        static let profileEssential = String(localized: "Essential")
        static let profileProfessional = String(localized: "Professional")

        static let appearanceTitle = String(localized: "Appearance")
        static let appearanceMode = String(localized: "Appearance mode")
        static let colorTheme = String(localized: "Color theme")
        static let font = String(localized: "Font")
        static let systemMonospaced = String(localized: "System Monospaced")
        static func size(_ points: Int) -> String { String(localized: "Size: \(points)pt") }
        static let decreaseFontSize = String(localized: "Decrease preview font size")
        static let increaseFontSize = String(localized: "Increase preview font size")

        static let readyTitle = String(localized: "You're all set")
        static let settingsHint = String(localized: "You can change any of these in Settings (⌘,)")
        static let summaryProfile = String(localized: "Profile")
        static let summaryTheme = String(localized: "Theme")
        static let summaryAppearance = String(localized: "Appearance")
        static let summaryFont = String(localized: "Font")
        static let summarySize = String(localized: "Size")
        static let summaryImportedFrom = String(localized: "Imported from")

        static let previewPrimaryFile = String(localized: "main.swift")
        static let previewSecondaryFile = String(localized: "utils.swift")

        static func featureTooltip(_ feature: ProfileFeature) -> String {
            switch feature {
            case .showBreadcrumbScope:
                return String(localized: "Show the current scope (function, class) in the breadcrumb bar above the editor.")
            case .showMinimap:
                return String(localized: "Show a zoomed-out preview of the file on the right side of the editor.")
            case .showGutterFolding:
                return String(localized: "Show fold/unfold arrows in the gutter to collapse code blocks.")
            case .compactStatusBar:
                return String(localized: "Use a single-line status bar instead of a full-height one.")
            case .showRunConfigurations:
                return String(localized: "Show run/debug configuration controls in the toolbar.")
            }
        }
    }
}
