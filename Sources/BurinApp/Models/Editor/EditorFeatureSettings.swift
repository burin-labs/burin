//
//  EditorFeatureSettings.swift
//  burin
//
//  Optional parts of the editor a person can show or hide.
//

import Foundation

enum EditorFeature: String, CaseIterable, Sendable {
    case minimap = "burin_showMinimap"
    case runConfigurations = "burin_showRunConfigurations"

    var title: String {
        switch self {
        case .minimap: "Show minimap"
        case .runConfigurations: "Show run configurations"
        }
    }

    var helpText: String {
        switch self {
        case .minimap: String(localized: "Show a code minimap on the right edge of the editor.")
        case .runConfigurations: String(localized: "Show the run configuration dropdown in the tab bar.")
        }
    }

    var isEnabledByDefault: Bool {
        switch self {
        case .minimap: false
        case .runConfigurations: true
        }
    }
}

@MainActor
final class EditorFeatureSettings: ObservableObject {
    static let shared = EditorFeatureSettings()

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func isEnabled(_ feature: EditorFeature) -> Bool {
        defaults.object(forKey: feature.rawValue) as? Bool ?? feature.isEnabledByDefault
    }

    func setEnabled(_ feature: EditorFeature, _ isEnabled: Bool) {
        objectWillChange.send()
        defaults.set(isEnabled, forKey: feature.rawValue)
    }
}

// The editor's two readers still use the old names; both lines go when they switch.
typealias EditorProfileManager = EditorFeatureSettings
extension EditorFeature {
    static let showMinimap = EditorFeature.minimap
    static let showRunConfigurations = EditorFeature.runConfigurations
}
