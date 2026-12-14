import XCTest
import SwiftUI
import ViewInspector
@testable import BurinApp

/// UI coverage for the inline editor find/replace surface.
@MainActor
final class FindReplaceUITests: XCTestCase {

    private func makeSUT(content: String = "Hello world\nHello again\nGoodbye") -> FindReplaceView {
        FindReplaceView(
            isPresented: .constant(true),
            documentContent: .constant(content),
            focusRequestToken: UUID()
        )
    }

    // MARK: - Structure

    func testRendersSearchField() throws {
        let sut = makeSUT()
        let view = try sut.inspect()

        // Should have a text field for search
        let textFields = view.findAll(ViewType.TextField.self)
        XCTAssertGreaterThanOrEqual(textFields.count, 1, "Should have at least one search TextField")
    }

    func testRendersNavigationButtons() throws {
        let sut = makeSUT()
        let view = try sut.inspect()

        // Should have chevron up/down for navigation
        let images = view.findAll(ViewType.Image.self)
        let systemNames = images.compactMap { try? $0.actualImage().name() }
        XCTAssertTrue(systemNames.contains("chevron.up"), "Should have previous match button")
        XCTAssertTrue(systemNames.contains("chevron.down"), "Should have next match button")
    }

    func testRendersAllCursorsAtMatchesButton() throws {
        let sut = makeSUT()
        let view = try sut.inspect()

        let images = view.findAll(ViewType.Image.self)
        let systemNames = images.compactMap { try? $0.actualImage().name() }
        XCTAssertTrue(systemNames.contains("plus.square.on.square"), "Should expose all-cursors-at-matches")
    }

    func testRendersOptionToggles() throws {
        let sut = makeSUT()
        let view = try sut.inspect()

        // Should have case-sensitive, whole-word, and regex toggles
        let toggles = view.findAll(ViewType.Toggle.self)
        XCTAssertEqual(toggles.count, 3, "Should have Aa (case), W (whole-word), and .* (regex) toggles")
    }

    func testRendersCloseButton() throws {
        let sut = makeSUT()
        let view = try sut.inspect()

        let images = view.findAll(ViewType.Image.self)
        let systemNames = images.compactMap { try? $0.actualImage().name() }
        XCTAssertTrue(systemNames.contains("xmark"), "Should have a close button with xmark icon")
    }

    func testReplaceRowHiddenByDefault() throws {
        let sut = makeSUT()
        let view = try sut.inspect()

        // Replace row should not be visible by default (showReplace starts false)
        let images = view.findAll(ViewType.Image.self)
        let systemNames = images.compactMap { try? $0.actualImage().name() }

        // The chevron.right indicates replace is collapsed (not chevron.down)
        XCTAssertTrue(systemNames.contains("chevron.right"), "Replace should be collapsed by default")
        XCTAssertFalse(systemNames.contains("arrow.right.arrow.left"), "Replace row should not be visible")
    }

    func testHasSearchFieldWithMagnifyingGlass() throws {
        let sut = makeSUT()
        let view = try sut.inspect()

        let images = view.findAll(ViewType.Image.self)
        let systemNames = images.compactMap { try? $0.actualImage().name() }
        XCTAssertTrue(systemNames.contains("magnifyingglass"), "Should have magnifying glass icon in search field")
    }

    // MARK: - Accessibility

    func testNavigationButtonsHaveAccessibilityLabels() throws {
        let sut = makeSUT()
        let view = try sut.inspect()

        let buttons = view.findAll(ViewType.Button.self)
        var foundPreviousLabel = false
        var foundNextLabel = false

        for button in buttons {
            if let label = try? button.accessibilityLabel().string() {
                if label.lowercased().contains("previous") { foundPreviousLabel = true }
                if label.lowercased().contains("next") { foundNextLabel = true }
            }
        }

        XCTAssertTrue(foundPreviousLabel, "Previous match button should have accessibility label")
        XCTAssertTrue(foundNextLabel, "Next match button should have accessibility label")
    }

    func testTogglesHaveAccessibilityLabels() throws {
        let sut = makeSUT()
        let view = try sut.inspect()

        let toggles = view.findAll(ViewType.Toggle.self)
        var labelCount = 0

        for toggle in toggles where (try? toggle.accessibilityLabel().string()) != nil {
            labelCount += 1
        }

        XCTAssertEqual(labelCount, 3, "All 3 option toggles should have accessibility labels")
    }
}
