//
//  BurinFontSize.swift
//  burin
//
//  Native text scaling. Metric values come from spec/design-metrics.json.
//

import BurinCore
import Observation
import SwiftUI

enum BurinFontScaleArea: CaseIterable {
    case ui
    case editor
    case agentTranscript

    var defaultsKey: String {
        switch self {
        case .ui:
            return "fontSizeAdjustment"
        case .editor:
            return "burin.accessibility.editorFontSizeAdjustment"
        case .agentTranscript:
            return "burin.accessibility.agentTranscriptFontSizeAdjustment"
        }
    }
}

enum BurinUIFontScale {
    private static let legacyDefaultsKey = "fontSizeAdjustment"

    static var adjustment: CGFloat {
        CGFloat(integerAdjustment(for: .ui))
    }

    static func integerAdjustment(
        for area: BurinFontScaleArea,
        defaults: UserDefaults = .standard
    ) -> Int {
        if defaults === UserDefaults.standard { FontScaleObserver.shared.trackRead() }
        if area == .ui || defaults.object(forKey: area.defaultsKey) != nil {
            return defaults.integer(forKey: area.defaultsKey)
        }
        return defaults.integer(forKey: legacyDefaultsKey)
    }

    static func adjustment(for area: BurinFontScaleArea, defaults: UserDefaults = .standard) -> CGFloat {
        CGFloat(integerAdjustment(for: area, defaults: defaults))
    }

    static func size(
        _ base: CGFloat,
        minimum: CGFloat? = nil,
        area: BurinFontScaleArea = .ui,
        defaults: UserDefaults = .standard
    ) -> CGFloat {
        max(minimum ?? max(8, base - 2), base + adjustment(for: area, defaults: defaults))
    }
}

/// Redraws every view that sized its text with `BurinUIFontScale` when a text
/// size setting changes. `UserDefaults` alone tells no view that it did.
private final class FontScaleObserver: Observable, @unchecked Sendable {
    static let shared = FontScaleObserver()

    private let registrar = ObservationRegistrar()
    private let seen = MutexBox<[Int]>(initialState: FontScaleObserver.stored())
    private var adjustments: [Int] { Self.stored() }

    private init() {
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: UserDefaults.standard, queue: nil
        ) { [weak self] _ in self?.defaultsChanged() }
    }

    func trackRead() {
        registrar.access(self, keyPath: \.adjustments)
    }

    private func defaultsChanged() {
        let current = Self.stored()
        let changed = seen.withLock { seen in
            defer { seen = current }
            return seen != current
        }
        if changed { registrar.withMutation(of: self, keyPath: \.adjustments) {} }
    }

    /// Reads the settings without tracking, so it is safe while the observer is being made.
    private static func stored() -> [Int] {
        BurinFontScaleArea.allCases.map {
            UserDefaults.standard.object(forKey: $0.defaultsKey) as? Int ?? .min
        }
    }
}

extension Font {
    static func burin(
        _ size: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default
    ) -> Font {
        .system(size: BurinUIFontScale.size(size), weight: weight, design: design)
    }
}
