import AppKit
import BurinCore
import XCTest
import SwiftUI
@testable import BurinApp

final class SettingsViewUITests: XCTestCase {

    func testEverySettingCategoryHasASettingsTab() {
        for category in SettingCategory.allCases {
            XCTAssertEqual(SettingsView.SettingsTab(category: category).rawValue, category.rawValue)
        }
    }

    func testUserProfileDestinationCopyRolesDifferWhenNeeded() {
        let tab = SettingsView.SettingsTab.userProfile
        XCTAssertEqual(tab.title, SettingsL10n.UserProfile.sidebarTitle)
        XCTAssertEqual(tab.pageTitle, SettingsL10n.UserProfile.pageTitle)
        XCTAssertEqual(tab.accessibleName, SettingsL10n.UserProfile.accessibleName)
        XCTAssertNotEqual(
            tab.title,
            tab.accessibleName,
            "Sidebar display label and accessible full name must be independently owned"
        )
        XCTAssertTrue(
            SettingsL10n.UserProfile.help.localizedCaseInsensitiveContains("automatically"),
            "Help copy must preserve that preferences are learned automatically"
        )
    }

    func testUserProfileSidebarLabelFitsDefaultWidthAndKeepsAccessibleName() {
        let tab = SettingsView.SettingsTab.userProfile
        let defaultSize = SettingsSidebarLabelMetrics.fontSize()
        XCTAssertTrue(
            SettingsSidebarLabelMetrics.fitsWithoutTruncation(tab.title, fontSize: defaultSize),
            "English sidebar label must fit the default 220 pt destination row"
        )

        // Moderate accessibility UI scaling still keeps the short label identifiable.
        let moderateSize = SettingsSidebarLabelMetrics.fontSize(
            uiScaleAdjustment: SettingsSidebarLabelMetrics.moderateUIScaleAdjustment
        )
        XCTAssertTrue(
            SettingsSidebarLabelMetrics.fitsWithoutTruncation(tab.title, fontSize: moderateSize),
            "English sidebar label must remain identifiable at +\(SettingsSidebarLabelMetrics.moderateUIScaleAdjustment) pt UI chrome scaling"
        )

        // At the maximum supported UI scale, truncation is a deliberate layout choice;
        // VoiceOver / tooltip still receive the full accessible name.
        let maxSize = SettingsSidebarLabelMetrics.fontSize(
            uiScaleAdjustment: SettingsSidebarLabelMetrics.maxSupportedUIScaleAdjustment
        )
        XCTAssertFalse(
            SettingsSidebarLabelMetrics.fitsWithoutTruncation(tab.title, fontSize: maxSize),
            "Max UI scale is expected to overflow; accessibleName must cover that case"
        )
        XCTAssertEqual(tab.accessibleName, SettingsL10n.UserProfile.accessibleName)

        // Prove the metric would catch the pre-fix long label at moderate scale.
        XCTAssertFalse(
            SettingsSidebarLabelMetrics.fitsWithoutTruncation(
                "Auto-learned preferences",
                fontSize: moderateSize
            ),
            "Regression seam must treat the old long label as overflowing at moderate UI scale"
        )
    }

    // MARK: - SettingsToggle Component

    @MainActor
    func testSearchRegistrationAndHighlightPreserveControlSize() {
        let content = Text("A setting").fixedSize()
        let baseline = NSHostingView(rootView: content).fittingSize
        XCTAssertGreaterThan(baseline.width, 0)
        XCTAssertGreaterThan(baseline.height, 0)

        for highlighted in [false, true] {
            let measured = NSHostingView(
                rootView: content.settingsSearchAnchor(.row(.reduceMotion), highlighted: highlighted)
            ).fittingSize
            XCTAssertEqual(measured.width, baseline.width, accuracy: 0.01)
            XCTAssertEqual(measured.height, baseline.height, accuracy: 0.01)
        }
    }

}
