//
//  BurinFontSize.swift
//  burin
//
//  Native text scaling. Metric values come from spec/design-metrics.json.
//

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

extension Font {
    static func burin(
        _ size: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default
    ) -> Font {
        .system(size: BurinUIFontScale.size(size), weight: weight, design: design)
    }
}
