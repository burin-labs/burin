import XCTest
@testable import BurinApp

@MainActor
final class EditorStateProviderTests: XCTestCase {

    func testInitialCursorPosition() {
        let provider = EditorStateProvider.shared
        // Lines count from 1.
        XCTAssertGreaterThanOrEqual(provider.cursorLine, 1)
    }

    // MARK: - Selected Text Tracking

    func testSelectedTextTracking() {
        let provider = EditorStateProvider.shared
        let originalSelected = provider.selectedText
        let originalSelections = provider.selections

        provider.selectedText = "func doSomething()"
        provider.selections = [
            EditorSelection(location: 0, length: 18),
            EditorSelection(location: 42)
        ]
        XCTAssertEqual(provider.selectedText, "func doSomething()")
        XCTAssertEqual(provider.primarySelection, EditorSelection(location: 0, length: 18))

        provider.selectedText = ""
        provider.selections = [EditorSelection(location: 0)]
        XCTAssertEqual(provider.selectedText, "")

        provider.selectedText = originalSelected
        provider.selections = originalSelections
    }
}
