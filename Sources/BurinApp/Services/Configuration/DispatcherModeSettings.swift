//
//  DispatcherModeSettings.swift
//  burin
//

import Foundation

enum DispatcherModeSettings {
    static let environmentKey = "BURIN_DISPATCHER"
    static let enabledDefaultsKey = "burin_dispatcherModeEnabled"

    static func isEnabled(
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if isTruthy(environment[environmentKey]) {
            return true
        }
        return defaults.bool(forKey: enabledDefaultsKey)
    }

    static func isTruthy(_ rawValue: String?) -> Bool {
        guard let value = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !value.isEmpty
        else {
            return false
        }
        return ["1", "true", "yes", "on"].contains(value)
    }
}
