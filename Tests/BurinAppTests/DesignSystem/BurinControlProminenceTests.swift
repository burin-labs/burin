import SwiftUI
import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
final class BurinControlProminenceTests: XCTestCase {
    func testProminenceControlSizes() {
        XCTAssertEqual(BurinControlProminence.primary.controlSize, .regular)
        XCTAssertEqual(BurinControlProminence.standard.controlSize, .regular)
        XCTAssertEqual(BurinControlProminence.destructive.controlSize, .regular)
        XCTAssertEqual(BurinControlProminence.compact.controlSize, .small)
    }

    func testPrimaryOwnsStrongerChromeThanStandard() {
        XCTAssertTrue(BurinControlProminence.primary.ownsButtonChrome)
        XCTAssertTrue(BurinControlProminence.standard.ownsButtonChrome)
        XCTAssertFalse(BurinControlProminence.compact.ownsButtonChrome)
        XCTAssertEqual(
            BurinControlProminence.primary.accessibilityIdentifierSuffix,
            "primary"
        )
    }

    func testFixtureCatalogExposesStableIdentifiers() throws {
        let view = BurinControlProminenceFixtures()
        let inspected = try view.inspect()

        XCTAssertNoThrow(try inspected.find(viewWithAccessibilityIdentifier: BurinControlProminenceFixtures.rootID))
        for prominence in BurinControlProminence.allCases {
            XCTAssertNoThrow(
                try inspected.find(viewWithAccessibilityIdentifier: BurinControlProminenceFixtures.id(prominence)),
                "Missing fixture for \(prominence.rawValue)"
            )
        }
        XCTAssertNoThrow(
            try inspected.find(viewWithAccessibilityIdentifier: BurinControlProminenceFixtures.idDisabled)
        )
    }

}
