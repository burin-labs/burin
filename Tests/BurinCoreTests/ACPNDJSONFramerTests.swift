import Foundation
import XCTest
@testable import BurinCore

final class ACPNDJSONFramerTests: XCTestCase {
    func testFramerWaitsForCompleteUTF8Notification() throws {
        let notification = ACPNotification(
            method: "session/update",
            params: .object(["message": .string("ready ✓")]),
        )
        var encoded = try JSONEncoder().encode(notification)
        encoded.append(UInt8(ascii: "\n"))
        let checkmark = Data("✓".utf8)
        let split = try XCTUnwrap(encoded.range(of: checkmark)?.lowerBound)

        var framer = ACPNDJSONFramer()
        XCTAssertTrue(framer.append(encoded[..<(split + 1)]).isEmpty)
        let messages = framer.append(encoded[(split + 1)...])

        XCTAssertEqual(messages.count, 1)
        guard case let .notification(decoded) = messages[0] else {
            return XCTFail("expected notification")
        }
        XCTAssertEqual(decoded.params?["message"]?.stringValue, "ready ✓")
    }
}
