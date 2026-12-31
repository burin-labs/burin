import XCTest
@testable import BurinApp

/// Tests for LayoutPreference persistence, backwards compatibility, and PanelPosition encoding.
final class LayoutPreferenceTests: XCTestCase {

    func testDefaultValues() {
        let pref = LayoutPreference.defaultLayout
        XCTAssertEqual(pref.fileTreePosition, .left)
        XCTAssertEqual(pref.llmPanelPosition, .right)
        XCTAssertEqual(pref.terminalPosition, .bottom)
        XCTAssertEqual(pref.debugSidebarPosition, .right)
        XCTAssertEqual(pref.fileTreeWidth, 240)
        XCTAssertEqual(pref.llmPanelWidth, 320)
        XCTAssertEqual(pref.terminalHeight, 180)
        XCTAssertFalse(pref.showTerminal)
        XCTAssertFalse(pref.keepDebugBarVisible)
        XCTAssertTrue(pref.showLLMPanel)
    }

    func testCodableRoundTrip() throws {
        var pref = LayoutPreference()
        pref.fileTreePosition = .right
        pref.llmPanelPosition = .left
        pref.fileTreeWidth = 300
        pref.showFileSidebar = false
        pref.llmPanelWidth = 400
        pref.terminalHeight = 200
        pref.showTerminal = true
        pref.keepDebugBarVisible = true
        pref.showLLMPanel = false
        pref.debugSidebarPosition = .left

        let data = try JSONEncoder().encode(pref)
        let decoded = try JSONDecoder().decode(LayoutPreference.self, from: data)

        XCTAssertEqual(decoded.fileTreePosition, .right)
        XCTAssertEqual(decoded.llmPanelPosition, .left)
        XCTAssertEqual(decoded.fileTreeWidth, 300)
        XCTAssertEqual(decoded.llmPanelWidth, 400)
        XCTAssertEqual(decoded.terminalHeight, 200)
        XCTAssertTrue(decoded.showTerminal)
        XCTAssertTrue(decoded.keepDebugBarVisible)
        XCTAssertFalse(decoded.showFileSidebar)
        XCTAssertFalse(decoded.showLLMPanel)
        XCTAssertEqual(decoded.debugSidebarPosition, .left)
    }

    func testBackwardsCompatibilityWithMissingFields() throws {
        // Old JSON from before panel dimensions/visibility were added.
        let oldJSON = """
        {"fileTreePosition":"left","llmPanelPosition":"right","terminalPosition":"bottom"}
        """
        let data = Data(oldJSON.utf8)
        let decoded = try JSONDecoder().decode(LayoutPreference.self, from: data)

        XCTAssertEqual(decoded.fileTreePosition, .left)
        XCTAssertEqual(decoded.llmPanelWidth, 320)
        XCTAssertFalse(decoded.showTerminal)
        XCTAssertTrue(decoded.showLLMPanel)
        XCTAssertEqual(decoded.debugSidebarPosition, .right)
    }
}
