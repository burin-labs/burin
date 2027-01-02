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
    static let sidebarWidth: CGFloat = 256
    static let sidebarHorizontalPadding: CGFloat = 10
    static let buttonHorizontalPadding: CGFloat = 10
    static let iconColumnWidth: CGFloat = 18
    static let iconTitleSpacing: CGFloat = 9
    /// Extra slack for glyph overhang / SwiftUI text layout vs AppKit measurement.
    static let layoutSafetyInset: CGFloat = 4
    /// Width available for the single-line destination title at default chrome.
    static var availableTitleWidth: CGFloat {
        sidebarWidth
            - (sidebarHorizontalPadding * 2)
            - (buttonHorizontalPadding * 2)
            - iconColumnWidth
            - iconTitleSpacing
            - layoutSafetyInset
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
