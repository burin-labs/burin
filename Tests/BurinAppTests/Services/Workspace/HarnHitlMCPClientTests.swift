import XCTest
import BurinCore
@testable import BurinApp

final class HarnHitlMCPClientTests: XCTestCase {
    func testInitializeUsesGeneratedStableProtocolMetadata() throws {
        let params = HarnHitlMCPClient.legacyInitializeParams()

        let object = try XCTUnwrap(params.objectValue)
        XCTAssertEqual(object["protocolVersion"]?.stringValue, HarnProtocolConstants.mcpProtocolVersion)
        XCTAssertNil(object["_meta"])
        XCTAssertEqual(object["clientInfo"]?.objectValue?["name"]?.stringValue, "burin")
        XCTAssertEqual(object["capabilities"]?.objectValue?.isEmpty, true)
    }
}
