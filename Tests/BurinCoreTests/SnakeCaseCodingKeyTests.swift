import Foundation
import XCTest
@testable import BurinCore

/// Wire names derived by `SnakeCaseCodingKey` must equal the snake_case spellings the
/// hand-written raw values carried, including acronyms that stock
/// `.convertFromSnakeCase` cannot round-trip.
final class SnakeCaseCodingKeyTests: XCTestCase {
    func testGoldenJSONRoundTripsThroughDerivedKeys() throws {
        let golden = """
        {"base_url":"https://x","http_status":200,"nested":{"mcp_server_name":"m","projection_id":"p"},\
        "session_id":"s","sha256_hash":"h"}
        """
        let decoded = try JSONDecoder().decode(SnakeKeyedSession.self, from: Data(golden.utf8))
        XCTAssertEqual(decoded.sessionID, "s")
        XCTAssertEqual(decoded.baseURL, "https://x")
        XCTAssertEqual(decoded.sha256Hash, "h")
        XCTAssertEqual(decoded.nested?.projectionID, "p")
        XCTAssertEqual(decoded.nested?.mcpServerName, "m")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        XCTAssertEqual(String(bytes: try encoder.encode(decoded), encoding: .utf8), golden)
    }

    func testMissingRequiredSnakeKeyStillThrows() {
        let camel = #"{"sessionID":"s","httpStatus":200}"#
        XCTAssertThrowsError(try JSONDecoder().decode(SnakeKeyedSession.self, from: Data(camel.utf8)))
    }

    func testAllKeysResolveEveryDerivedWireName() {
        typealias Keys = SnakeKeyedProjection.CodingKeys
        XCTAssertEqual(Keys.snakeCase("URLString"), "url_string")
        XCTAssertEqual(Keys.snakeCase("already_snake"), "already_snake")
        XCTAssertEqual(Keys.snakeCase("allowDataURIs"), "allow_data_uris")
        XCTAssertEqual(Keys.snakeCase("URLsForHost"), "urls_for_host")
        XCTAssertEqual(Keys(stringValue: "projection_id"), .projectionID)
        XCTAssertNil(Keys(stringValue: "projectionID"))
        XCTAssertNil(Keys(intValue: 0))
    }
}

private struct SnakeKeyedSession: Codable, Equatable {
    var sessionID: String
    var baseURL: String?
    var sha256Hash: String?
    var httpStatus: Int
    var nested: SnakeKeyedProjection?
    private enum CodingKeys: String, SnakeCaseCodingKey { case sessionID, baseURL, sha256Hash, httpStatus, nested }
}

private struct SnakeKeyedProjection: Codable, Equatable {
    var projectionID: String
    var mcpServerName: String?
    enum CodingKeys: String, SnakeCaseCodingKey { case projectionID, mcpServerName }
}
