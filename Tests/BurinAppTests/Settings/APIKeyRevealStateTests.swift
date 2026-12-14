import XCTest
@testable import BurinApp

/// The reveal ("eye") control on an API-key row. Clicking it on an empty row
/// did not visibly change anything, which read as a broken toggle.
final class APIKeyRevealStateTests: XCTestCase {

    func testEmptyRowCannotReveal() {
        XCTAssertFalse(APIKeyRevealState.canReveal(input: ""))
        XCTAssertFalse(APIKeyRevealState.canReveal(input: "   "))
        XCTAssertFalse(APIKeyRevealState.canReveal(input: "\n\t "))
        XCTAssertTrue(APIKeyRevealState.canReveal(input: "sk-ant-example"))
    }

    /// The reported bug: on an empty row the icon must not flip, because there
    /// is nothing to reveal. It now stays on "eye" whatever the toggle says.
    func testEmptyRowIconNeverClaimsRevealedState() {
        for toggle in [true, false] {
            XCTAssertEqual(
                APIKeyRevealState.iconName(toggle: toggle, input: ""),
                "eye",
                "an empty row must never render the crossed-out (revealed) icon"
            )
            XCTAssertFalse(APIKeyRevealState.isRevealed(toggle: toggle, input: ""))
        }
    }

    func testFilledRowTogglesBothWays() {
        let key = "sk-ant-example"
        XCTAssertFalse(APIKeyRevealState.isRevealed(toggle: false, input: key))
        XCTAssertEqual(APIKeyRevealState.iconName(toggle: false, input: key), "eye")

        XCTAssertTrue(APIKeyRevealState.isRevealed(toggle: true, input: key))
        XCTAssertEqual(APIKeyRevealState.iconName(toggle: true, input: key), "eye.slash")
    }

    /// Revealing a key and then clearing the field must not stand the icon in
    /// the "visible" state over an empty box.
    func testClearingARevealedFieldReturnsTheIconToHidden() {
        var input = "sk-ant-example"
        let toggle = true
        XCTAssertEqual(APIKeyRevealState.iconName(toggle: toggle, input: input), "eye.slash")

        input = ""
        XCTAssertEqual(APIKeyRevealState.iconName(toggle: toggle, input: input), "eye")
        XCTAssertFalse(APIKeyRevealState.isRevealed(toggle: toggle, input: input))
    }

    func testAccessibilityExplainsWhyAnEmptyRowIsInert() {
        let empty = APIKeyRevealState.accessibilityLabel(toggle: false, input: "")
        let emptyHint = APIKeyRevealState.accessibilityHint(input: "")
        let filled = APIKeyRevealState.accessibilityLabel(toggle: false, input: "sk-x")

        XCTAssertNotEqual(empty, filled, "an inert control must not read like a live one")
        XCTAssertFalse(emptyHint.isEmpty)
        XCTAssertNotEqual(emptyHint, APIKeyRevealState.accessibilityHint(input: "sk-x"))
    }
}
