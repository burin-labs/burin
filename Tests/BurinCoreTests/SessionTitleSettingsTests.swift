import XCTest
@testable import BurinCore

final class SessionTitleSettingsTests: XCTestCase {
    private var tempDir: String!
    private var configPath: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = NSTemporaryDirectory() + "SessionTitleSettingsTests-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        configPath = (tempDir as NSString).appendingPathComponent("config.json")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: tempDir)
        tempDir = nil
        configPath = nil
        try super.tearDownWithError()
    }

    func testDefaultNamesSessionsFromTheWork() {
        let settings = SessionTitleSettings.load(path: configPath)
        XCTAssertEqual(settings.mode, .smart)
        XCTAssertEqual(settings.model, "auto")
        XCTAssertTrue(settings.usesSharedPipeline)
        XCTAssertFalse(settings.usesOnDeviceModel)
    }

    func testOnlyOneModeReachesEachNamer() {
        XCTAssertTrue(SessionTitleSettings(mode: .smart).usesSharedPipeline)
        XCTAssertFalse(SessionTitleSettings(mode: .smart).usesOnDeviceModel)
        // Instant promises the name never leaves the device, so it must not
        // reach the shared pipeline, which makes a network call.
        XCTAssertFalse(SessionTitleSettings(mode: .instant).usesSharedPipeline)
        XCTAssertTrue(SessionTitleSettings(mode: .instant).usesOnDeviceModel)
        XCTAssertFalse(SessionTitleSettings(mode: .off).usesSharedPipeline)
        XCTAssertFalse(SessionTitleSettings(mode: .off).usesOnDeviceModel)
    }

    func testWritingTheBlockPreservesUnrelatedKeys() throws {
        let seeded: [String: Any] = [
            "tui": ["theme": "dark"],
            "notifications": ["enabled": true]
        ]
        try JSONSerialization.data(withJSONObject: seeded)
            .write(to: URL(fileURLWithPath: configPath))

        try SessionTitleSettings.update(path: configPath) { $0.mode = .off }

        let raw = try JSONSerialization.jsonObject(
            with: Data(contentsOf: URL(fileURLWithPath: configPath))
        ) as? [String: Any]
        XCTAssertEqual((raw?["tui"] as? [String: Any])?["theme"] as? String, "dark")
        XCTAssertEqual((raw?["notifications"] as? [String: Any])?["enabled"] as? Bool, true)
        XCTAssertEqual(SessionTitleSettings.load(path: configPath).mode, .off)
    }

    func testUnreadableConfigDegradesToDefaults() throws {
        try "{ not json".write(toFile: configPath, atomically: true, encoding: .utf8)
        XCTAssertEqual(SessionTitleSettings.load(path: configPath).mode, .smart)
    }

    func testUnknownModeFromANewerBuildDegradesToDefault() throws {
        let seeded: [String: Any] = ["sessionTitles": ["mode": "telepathic", "model": "auto"]]
        try JSONSerialization.data(withJSONObject: seeded)
            .write(to: URL(fileURLWithPath: configPath))
        // A mode this build does not know must not take the whole block down;
        // the user still gets naming rather than silence.
        XCTAssertEqual(SessionTitleSettings.load(path: configPath).mode, .smart)
    }

    /// Swift and Rust parity lock, the Swift half.
    ///
    /// `SessionTitleSettings` and the TUI's `session_title_config` decode the
    /// SAME top-level `sessionTitles` document but cannot share code, and BOTH
    /// surfaces re-encode `config.json` whole. A field one side knows about and
    /// the other does not is therefore dropped on the other side's next write.
    /// Both suites decode this one committed fixture, so a rename or a dropped
    /// field fails a test instead of silently losing a user's setting.
    func testCanonicalFixtureRoundTripsAllFields() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: Self.fixturePath(
            "session-title-config.canonical.json"
        )))
        let decoded = try JSONDecoder().decode(SessionTitleSettings.self, from: data)
        XCTAssertEqual(decoded.mode, .instant)
        XCTAssertEqual(decoded.model, "claude-haiku")

        let reencoded = try JSONSerialization.jsonObject(
            with: try JSONEncoder().encode(decoded)
        ) as? [String: Any]
        let original = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(
            reencoded?.keys.sorted(), original?.keys.sorted(),
            "re-encoding must not add or drop a key"
        )
    }

    /// The wire spellings are the contract with Rust and with any config file a
    /// person hand-edits. Renaming a case must fail here, not in the field.
    func testModeWireSpellingsAreStable() {
        XCTAssertEqual(SessionTitleMode.smart.rawValue, "smart")
        XCTAssertEqual(SessionTitleMode.instant.rawValue, "instant")
        XCTAssertEqual(SessionTitleMode.off.rawValue, "off")
        XCTAssertEqual(SessionTitleMode.allCases.count, 3)
    }

    static func fixturePath(_ name: String) -> String {
        // Tests/BurinCoreTests/<file> -> repo root -> test-fixtures/<name>
        let here = URL(fileURLWithPath: #filePath)
        return here
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("test-fixtures")
            .appendingPathComponent(name)
            .path
    }
}
