import Foundation
import XCTest
@testable import BurinCore

final class SignalsSettingsTests: XCTestCase {
    /// Rust's `signals_config` decodes the same fixture. Every field is
    /// non-default there, re-encoding must keep every key, and the projected
    /// pipeline input must match the fixture's `pipelineInput` object, so a
    /// rename on either surface fails a test instead of dropping a setting.
    func testCanonicalFixtureRoundTripsAndProjectsEveryField() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: SessionTitleSettingsTests.fixturePath(
            "signals-config.canonical.json"
        )))
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let configData = try JSONSerialization.data(withJSONObject: try XCTUnwrap(fixture["config"]))
        let decoded = try JSONDecoder().decode(SignalsSettings.self, from: configData)
        XCTAssertFalse(decoded.enabled)
        XCTAssertTrue(decoded.showInTranscript)
        XCTAssertEqual(decoded.minimumSeverity, .warning)
        XCTAssertEqual(decoded.fallback, SignalsSettings.Fallback.none)

        let reencoded = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(decoded)) as? NSDictionary
        XCTAssertEqual(reencoded, fixture["config"] as? NSDictionary)

        let projected = try JSONSerialization.jsonObject(
            with: HarnValueJSONCodec.data(.dict(["signals": decoded.pipelineInputValue]))
        ) as? NSDictionary
        XCTAssertEqual(projected, fixture["pipelineInput"] as? NSDictionary)
    }
}
