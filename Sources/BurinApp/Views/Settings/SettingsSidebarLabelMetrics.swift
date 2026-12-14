//
//  SettingsSidebarLabelMetrics.swift
//  burin
//
//  Width budget for the settings sidebar destination row. Keeps truncation
//  decisions and accessible-name fallbacks measurable at the UI seam.
//

import AppKit
import Foundation

enum SettingsSidebarLabelMetrics {
    static let sidebarWidth: CGFloat = 220
    static let sidebarHorizontalPadding: CGFloat = 10
    static let buttonHorizontalPadding: CGFloat = 10
    static let iconColumnWidth: CGFloat = 18
    static let iconTitleSpacing: CGFloat = 9
    /// Extra slack for glyph overhang / SwiftUI text layout vs AppKit measurement.
    static let layoutSafetyInset: CGFloat = 4
    /// Moderate UI chrome scale used for non-truncation regressions.
    static let moderateUIScaleAdjustment = 2
    /// Matches the UI chrome stepper range in Settings → Accessibility.
    static let maxSupportedUIScaleAdjustment = 10

    /// Width available for the single-line destination title at default chrome.
    static var availableTitleWidth: CGFloat {
        sidebarWidth
            - (sidebarHorizontalPadding * 2)
            - (buttonHorizontalPadding * 2)
            - iconColumnWidth
            - iconTitleSpacing
            - layoutSafetyInset
    }

    /// Mirrors `BurinUIFontScale.size` without reading process-wide defaults.
    static func fontSize(
        base: CGFloat = BurinFontSize.body,
        uiScaleAdjustment: Int = 0
    ) -> CGFloat {
        max(max(8, base - 2), base + CGFloat(uiScaleAdjustment))
    }

    static func titleWidth(
        _ title: String,
        fontSize: CGFloat,
        weight: NSFont.Weight = .medium
    ) -> CGFloat {
        let font = NSFont.systemFont(ofSize: fontSize, weight: weight)
        return ceil((title as NSString).size(withAttributes: [.font: font]).width)
    }

    static func fitsWithoutTruncation(
        _ title: String,
        fontSize: CGFloat,
        availableWidth: CGFloat = availableTitleWidth
    ) -> Bool {
        titleWidth(title, fontSize: fontSize) <= availableWidth
    }
}
