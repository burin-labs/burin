//
//  DefaultWorkspaceMountModeSettings.swift
//  BurinApp
//

import Foundation

enum DefaultWorkspaceMountModeSettings {
    static let defaultsKey = "burin_defaultWorkspaceMountMode"
    static let defaultMode: MountMode = .readOnly

    static func load(defaults: UserDefaults = .standard) -> MountMode {
        guard let raw = defaults.string(forKey: defaultsKey),
              let mode = MountMode(rawValue: raw) else {
            return defaultMode
        }
        return mode
    }

    static func set(_ mode: MountMode, defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: defaultsKey)
    }
}

extension MountMode: Identifiable {
    public var id: String { rawValue }

    var displayName: String {
        switch self {
        case .readOnly:
            return String(localized: "Read only")
        case .extend:
            return String(localized: "Read/write")
        case .sandboxed:
            return String(localized: "Sandboxed")
        }
    }

    var permissionSummary: String {
        switch self {
        case .readOnly:
            return String(localized: "The agent can read and search this root, but edits stay blocked.")
        case .extend:
            return String(localized: "The agent can read, search, and edit files in this root.")
        case .sandboxed:
            return String(localized: "The agent can work in this root as a bounded sandbox.")
        }
    }
}
