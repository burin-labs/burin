//
//  EditorProfile.swift
//  burin
//
//  Editor experience profiles: Essential (minimal) vs Professional (feature-rich).
//  Per-feature overrides let users cherry-pick from either profile.
//

import Foundation
import Combine
import os

private let editorProfileLogger = Logger(subsystem: "com.burin.code", category: "EditorProfile")

// MARK: - Profile

enum EditorProfile: String, CaseIterable, Codable {
    case essential = "Essential"
    case professional = "Professional"

    var description: String {
        switch self {
        case .essential:
            return "Clean, minimal interface. Best for focused coding with fewer distractions."
        case .professional:
            return "Feature-rich interface with run configs, breadcrumb scope, and expanded status bar."
        }
    }

    func defaultValue(for feature: ProfileFeature) -> Bool {
        switch self {
        case .essential:
            return feature.essentialDefault
        case .professional:
            return feature.professionalDefault
        }
    }
}

// MARK: - Feature flags

enum ProfileFeature: String, CaseIterable, Codable {
    case showBreadcrumbScope = "Show breadcrumb scope"
    case showMinimap = "Show minimap"
    case showGutterFolding = "Show code folding"
    case compactStatusBar = "Compact status bar"
    case showRunConfigurations = "Show run configurations"

    var essentialDefault: Bool {
        switch self {
        case .showBreadcrumbScope: return false
        case .showMinimap: return false
        case .showGutterFolding: return false
        case .compactStatusBar: return true
        case .showRunConfigurations: return true
        }
    }

    var professionalDefault: Bool {
        switch self {
        case .showBreadcrumbScope: return true
        case .showMinimap: return true
        case .showGutterFolding: return true
        case .compactStatusBar: return false
        case .showRunConfigurations: return true
        }
    }

    var helpText: String {
        switch self {
        case .showBreadcrumbScope:
            return String(localized: "Display the current function or class scope in the editor breadcrumbs.")
        case .showMinimap:
            return String(localized: "Show a code minimap on the right edge of the editor.")
        case .showGutterFolding:
            return String(localized: "Display fold/unfold arrows in the editor gutter.")
        case .compactStatusBar:
            return String(localized: "Use a compact status bar with fewer details.")
        case .showRunConfigurations:
            return String(localized: "Show the run configuration dropdown in the tab bar.")
        }
    }
}

// MARK: - Manager

@MainActor
class EditorProfileManager: ObservableObject {
    static let shared = EditorProfileManager()

    /// The UserDefaults instance used for persistence. Tests inject an
    /// isolated suite so parallel runs don't stomp on each other.
    private let userDefaults: UserDefaults

    @Published var profile: EditorProfile {
        didSet {
            userDefaults.set(profile.rawValue, forKey: "burin_editorProfile")
        }
    }

    /// Per-feature overrides. When nil, the profile default is used.
    @Published var featureOverrides: [ProfileFeature: Bool] = [:] {
        didSet { saveOverrides() }
    }

    init(defaults: UserDefaults = .standard) {
        self.userDefaults = defaults
        let raw = defaults.string(forKey: "burin_editorProfile") ?? ""
        self.profile = EditorProfile(rawValue: raw) ?? .essential
        self.featureOverrides = Self.loadOverrides(defaults: defaults)
    }

    func isEnabled(_ feature: ProfileFeature) -> Bool {
        featureOverrides[feature] ?? profile.defaultValue(for: feature)
    }

    func setOverride(_ feature: ProfileFeature, value: Bool?) {
        featureOverrides[feature] = value
    }

    func resetToProfileDefaults() {
        featureOverrides = [:]
    }

    // MARK: - Persistence

    private func saveOverrides() {
        let dict = featureOverrides.reduce(into: [String: Bool]()) { result, pair in
            result[pair.key.rawValue] = pair.value
        }
        do {
            let data = try JSONEncoder().encode(dict)
            userDefaults.set(data, forKey: "burin_featureOverrides")
        } catch {
            editorProfileLogger.error("Failed to encode editor profile overrides: \(error.localizedDescription)")
        }
    }

    private static func loadOverrides(defaults: UserDefaults = .standard) -> [ProfileFeature: Bool] {
        guard let data = defaults.data(forKey: "burin_featureOverrides") else { return [:] }
        let dict: [String: Bool]
        do {
            dict = try JSONDecoder().decode([String: Bool].self, from: data)
        } catch {
            editorProfileLogger.error("Failed to decode editor profile overrides: \(error.localizedDescription)")
            return [:]
        }
        var result: [ProfileFeature: Bool] = [:]
        for (key, value) in dict {
            if let feature = ProfileFeature(rawValue: key) {
                result[feature] = value
            }
        }
        return result
    }
}
