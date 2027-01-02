import SwiftUI
import ViewInspector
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

    func testOneZoomScalesEverythingInProportion() {
        let zoom = BurinZoom(defaults: defaults)
        zoom[.editor] = 2
        zoom[.ui] = 50
        XCTAssertEqual(zoom[.ui], 6)
        XCTAssertEqual(zoom.size(10), 16)
        XCTAssertEqual(zoom.size(10, .editor), 19, "The editor must stay 20% larger than the rest.")
        XCTAssertEqual(BurinZoom(defaults: defaults).all, zoom.all)
        zoom[.ui] = -50
        XCTAssertEqual(zoom.size(10), 8)
        XCTAssertEqual(zoom.size(10, .editor), 9.5)
    }

    func testAViewIsRedrawnWhenTheTextSizeSettingChanges() {
        struct Label: View {
            let drawn: () -> Void
            var body: some View {
                drawn()
                return Text(verbatim: "Files").font(.burin(BurinFontSize.body)).fixedSize()
            }
        }
        let zoom = BurinZoom.shared
        let (saved, defaults) = (zoom[.ui], zoom.defaults)
        zoom.defaults = nil
        defer { zoom[.ui] = saved; zoom.defaults = defaults }
        zoom[.ui] = 0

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

        zoom[.ui] = 0
        settle()
        XCTAssertEqual(draws, before, "The same size redrew the view.")

        zoom[.ui] = 6
        settle()
        XCTAssertGreaterThan(draws, before)
        XCTAssertGreaterThan(hosting.fittingSize.height, height)
    }

    func testTheProjectNameFollowsTheZoom() throws {
        let zoom = BurinZoom.shared
        let (saved, defaults) = (zoom[.ui], zoom.defaults)
        zoom.defaults = nil
        defer { zoom[.ui] = saved; zoom.defaults = defaults }
        let fileSystem = FileSystemModel()
        for (step, size) in [(-2, 10.5), (0, 13), (4, 18), (6, 21)] {
            zoom[.ui] = step
            let tree = FileTreeView(fileSystem: fileSystem, selection: SelectedFile(), highlightedDirectoryPath: .constant(nil))
            let name = try tree.inspect().find(text: fileSystem.focusedRootDisplayName)
            XCTAssertEqual(try name.attributes().font().size(), size, "at step \(step)")
        }
    }

    func testSingleHandModeRaisesMinimumHitTarget() {
        XCTAssertEqual(AccessibilityPreferences.minimumHitTarget(defaults: defaults), 0)

        defaults.set(true, forKey: BurinAccessibilityDefaultsKey.singleHandInput)

        XCTAssertEqual(AccessibilityPreferences.minimumHitTarget(defaults: defaults), 44)
    }
}
