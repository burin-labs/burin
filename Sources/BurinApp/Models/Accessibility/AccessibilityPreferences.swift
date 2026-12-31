//
//  AccessibilityPreferences.swift
//  burin
//
//  User-facing accessibility preferences that need to be readable from
//  small SwiftUI surfaces without pulling in the full Settings view.
//

import AppKit
import Foundation
import SwiftUI

enum BurinAccessibilityDefaultsKey {
    static let reduceMotion = "burin.accessibility.reduceMotion"
    static let screenReaderAgentOutput = "burin.accessibility.screenReaderAgentOutput"
    static let singleHandInput = "burin.accessibility.singleHandInput"
}

@MainActor
final class AccessibilityPreferences: ObservableObject {
    private let defaults: UserDefaults

    @Published var reduceMotionEnabled: Bool {
        didSet { defaults.set(reduceMotionEnabled, forKey: BurinAccessibilityDefaultsKey.reduceMotion) }
    }

    @Published var screenReaderAgentOutputEnabled: Bool {
        didSet {
            defaults.set(
                screenReaderAgentOutputEnabled,
                forKey: BurinAccessibilityDefaultsKey.screenReaderAgentOutput
            )
        }
    }

    @Published var singleHandInputEnabled: Bool {
        didSet { defaults.set(singleHandInputEnabled, forKey: BurinAccessibilityDefaultsKey.singleHandInput) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.reduceMotionEnabled = defaults.bool(forKey: BurinAccessibilityDefaultsKey.reduceMotion)
        self.screenReaderAgentOutputEnabled = defaults.bool(
            forKey: BurinAccessibilityDefaultsKey.screenReaderAgentOutput
        )
        self.singleHandInputEnabled = defaults.bool(forKey: BurinAccessibilityDefaultsKey.singleHandInput)
    }

    /// Motion is reduced when either the system setting or Burin's own switch asks for it.
    nonisolated static func shouldReduceMotion(
        systemReducedMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
        defaults: UserDefaults = .standard
    ) -> Bool {
        systemReducedMotion || defaults.bool(forKey: BurinAccessibilityDefaultsKey.reduceMotion)
    }

    static func minimumHitTarget(defaults: UserDefaults = .standard) -> CGFloat {
        defaults.bool(forKey: BurinAccessibilityDefaultsKey.singleHandInput) ? 44 : 0
    }
}
