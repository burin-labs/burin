import AppKit
import BurinCore
import XCTest
import SwiftUI
@testable import BurinApp

final class SettingsViewUITests: XCTestCase {

    func testEverySettingOpensOnThePageThatShowsIt() {
        typealias Tab = SettingsView.SettingsTab
        XCTAssertEqual(Set(SettingCategory.allCases.map(Tab.init(category:))), Set(Tab.allCases))

        // About, language, and tips live in General although their categories do not.
        for row in [SettingsRow.about, .conversationLanguage, .showWelcomeTips] {
            XCTAssertEqual(Tab(rowID: row.rawValue, category: row.category), .general, "\(row)")
        }
        XCTAssertEqual(SettingsDestination.apiKeys.tab, .models)
        XCTAssertEqual(SettingsDestination.privacy.tab, .permissions)
        XCTAssertEqual(SettingsDestination.spendingLimit.tab, .agent)
        XCTAssertEqual(SettingsDestination.spendingLimit.rowID, SettingsRow.spendingLimit.rawValue)
        XCTAssertEqual(SettingsDestination.setting(SettingsRegistry.ollamaNumCtx).tab, .models)
        XCTAssertEqual(SettingsDestination.setting(SettingsRegistry.otelEnabled).tab, .permissions)
    }

    func testSidebarLabelsFitAtModerateTextScaling() {
        let size = SettingsSidebarLabelMetrics.fontSize(
            uiScaleAdjustment: SettingsSidebarLabelMetrics.moderateUIScaleAdjustment
        )
        for tab in SettingsView.SettingsTab.allCases {
            XCTAssertTrue(SettingsSidebarLabelMetrics.fitsWithoutTruncation(tab.title, fontSize: size), tab.title)
        }
        // The measurement still catches a label that is too long.
        XCTAssertFalse(SettingsSidebarLabelMetrics.fitsWithoutTruncation(
            "Appearance, accessibility and themes", fontSize: size
        ))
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
