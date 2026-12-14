import XCTest
@testable import BurinApp
import AcceptanceSupport

@MainActor
final class AccessibilityPreferencesTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "AccessibilityPreferencesTests-\(UUID().uuidString)"
        defaults = TestUserDefaults.suite(suiteName)!
    }

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        try await super.tearDown()
    }

    func testPreferencesPersistToDefaults() {
        let preferences = AccessibilityPreferences(defaults: defaults)

        preferences.reduceMotionEnabled = true
        preferences.screenReaderAgentOutputEnabled = true
        preferences.singleHandInputEnabled = true

        XCTAssertTrue(defaults.bool(forKey: BurinAccessibilityDefaultsKey.reduceMotion))
        XCTAssertTrue(defaults.bool(forKey: BurinAccessibilityDefaultsKey.screenReaderAgentOutput))
        XCTAssertTrue(defaults.bool(forKey: BurinAccessibilityDefaultsKey.singleHandInput))
    }

    func testReduceMotionCombinesSystemAndUserPreference() {
        XCTAssertFalse(AccessibilityPreferences.shouldReduceMotion(systemReducedMotion: false, defaults: defaults))
        XCTAssertTrue(AccessibilityPreferences.shouldReduceMotion(systemReducedMotion: true, defaults: defaults))

        defaults.set(true, forKey: BurinAccessibilityDefaultsKey.reduceMotion)

        XCTAssertTrue(AccessibilityPreferences.shouldReduceMotion(systemReducedMotion: false, defaults: defaults))
    }

    func testFontScaleAreasFallbackToLegacyZoomUntilOverridden() {
        defaults.set(2, forKey: "fontSizeAdjustment")

        XCTAssertEqual(BurinUIFontScale.integerAdjustment(for: .ui, defaults: defaults), 2)
        XCTAssertEqual(BurinUIFontScale.integerAdjustment(for: .editor, defaults: defaults), 2)
        XCTAssertEqual(BurinUIFontScale.integerAdjustment(for: .agentTranscript, defaults: defaults), 2)

        defaults.set(5, forKey: BurinFontScaleArea.editor.defaultsKey)
        defaults.set(3, forKey: BurinFontScaleArea.agentTranscript.defaultsKey)

        XCTAssertEqual(BurinUIFontScale.integerAdjustment(for: .editor, defaults: defaults), 5)
        XCTAssertEqual(BurinUIFontScale.integerAdjustment(for: .agentTranscript, defaults: defaults), 3)
    }

    func testSingleHandModeRaisesMinimumHitTarget() {
        XCTAssertEqual(AccessibilityPreferences.minimumHitTarget(defaults: defaults), 0)

        defaults.set(true, forKey: BurinAccessibilityDefaultsKey.singleHandInput)

        XCTAssertEqual(AccessibilityPreferences.minimumHitTarget(defaults: defaults), 44)
    }
}
