import SwiftUI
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

    func testAViewIsRedrawnWhenTheTextSizeSettingChanges() {
        struct Label: View {
            let drawn: () -> Void
            var body: some View {
                drawn()
                return Text(verbatim: "Files").font(.burin(BurinFontSize.body)).fixedSize()
            }
        }
        // Saved settings are shared by every test process running now. The argument
        // domain is this process's own and is read ahead of them.
        let original = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain(original, forName: UserDefaults.argumentDomain) }
        func setArgument(_ value: Int, for key: String) {
            var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            arguments[key] = value
            UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        }
        let key = BurinFontScaleArea.ui.defaultsKey
        setArgument(0, for: key)

        var draws = 0
        let hosting = NSHostingView(rootView: Label { draws += 1 })
        func settle() {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            hosting.layoutSubtreeIfNeeded()
        }
        settle()
        let height = hosting.fittingSize.height
        let before = draws

        setArgument(1, for: "AccessibilityPreferencesTests.unrelated")
        settle()
        XCTAssertEqual(draws, before, "An unrelated setting redrew the view.")

        setArgument(6, for: key)
        settle()
        XCTAssertGreaterThan(draws, before)
        XCTAssertGreaterThan(hosting.fittingSize.height, height)
    }

    func testSingleHandModeRaisesMinimumHitTarget() {
        XCTAssertEqual(AccessibilityPreferences.minimumHitTarget(defaults: defaults), 0)

        defaults.set(true, forKey: BurinAccessibilityDefaultsKey.singleHandInput)

        XCTAssertEqual(AccessibilityPreferences.minimumHitTarget(defaults: defaults), 44)
    }
}
