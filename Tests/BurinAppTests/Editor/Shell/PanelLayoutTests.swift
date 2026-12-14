import XCTest
@testable import BurinApp

/// Panel preference persistence and decoding.
final class PanelLayoutTests: XCTestCase {

    // MARK: - Layout Preference Persistence

    func testFileTreeWidthPreservesOnEncode() throws {
        var pref = LayoutPreference()
        pref.fileTreeWidth = 350
        let data = try JSONEncoder().encode(pref)
        let decoded = try JSONDecoder().decode(LayoutPreference.self, from: data)
        XCTAssertEqual(decoded.fileTreeWidth, 350)
    }

    func testMinimumDimensions() {
        // File tree should have a reasonable minimum
        let minFileTree: CGFloat = 120
        let defaultFileTree: CGFloat = LayoutPreference.defaultLayout.fileTreeWidth
        XCTAssertGreaterThanOrEqual(defaultFileTree, minFileTree,
            "Default file tree width should be at least \(minFileTree)")
    }

    // MARK: - Partial Saved Layouts

    func testDecodePartialLayoutsUsesDeclaredDefaults() throws {
        var positionsOnly = LayoutPreference.defaultLayout
        positionsOnly.fileTreePosition = .right
        positionsOnly.llmPanelPosition = .left
        var partialDimensions = LayoutPreference.defaultLayout
        partialDimensions.fileTreeWidth = 180
        partialDimensions.showLLMPanel = false

        let cases: [(json: String, expected: LayoutPreference)] = [
            ("{\"fileTreePosition\":\"right\",\"llmPanelPosition\":\"left\"}", positionsOnly),
            ("{\"fileTreeWidth\":180,\"showLLMPanel\":false}", partialDimensions)
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        for testCase in cases {
            let decoded = try JSONDecoder().decode(LayoutPreference.self, from: Data(testCase.json.utf8))
            XCTAssertEqual(try encoder.encode(decoded), try encoder.encode(testCase.expected), testCase.json)
        }
    }

    // MARK: - Collapse/Restore Dimensions

    func testCollapsedDimensionsPreserved() throws {
        var pref = LayoutPreference()
        pref.lastFileTreeWidth = 300
        pref.lastLLMPanelWidth = 400
        pref.lastTerminalHeight = 250

        let data = try JSONEncoder().encode(pref)
        let decoded = try JSONDecoder().decode(LayoutPreference.self, from: data)

        XCTAssertEqual(decoded.lastFileTreeWidth, 300)
        XCTAssertEqual(decoded.lastLLMPanelWidth, 400)
        XCTAssertEqual(decoded.lastTerminalHeight, 250)
    }

}
