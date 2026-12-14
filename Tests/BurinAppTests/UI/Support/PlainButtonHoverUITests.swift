import XCTest
import SwiftUI
import ViewInspector
@testable import BurinApp

@MainActor
final class PlainButtonHoverUITests: XCTestCase {

    // MARK: - PlainButtonHoverModifier

    func testModifierAppliesWithoutCrash() throws {
        let sut = Button("Test") {}
            .buttonStyle(.plain)
            .plainButtonHover()

        let view = try sut.inspect()
        // Should be inspectable without crash — proves the modifier composes correctly
        XCTAssertNoThrow(try view.button())
    }

    func testModifierOnMultipleButtons() throws {
        let sut = HStack {
            Button("A") {}.buttonStyle(.plain).plainButtonHover()
            Button("B") {}.buttonStyle(.plain).plainButtonHover()
            Button("C") {}.buttonStyle(.plain).plainButtonHover()
        }

        let view = try sut.inspect()
        let buttons = view.findAll(ViewType.Button.self)
        XCTAssertEqual(buttons.count, 3, "All 3 buttons should render with hover modifier")
    }
}
