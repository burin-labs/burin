import XCTest
@testable import BurinCore

final class NotificationSettingsTests: XCTestCase {
    private var tempDir: String!
    private var configPath: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = NSTemporaryDirectory() + "NotificationSettingsTests-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        configPath = (tempDir as NSString).appendingPathComponent("config.json")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: tempDir)
        tempDir = nil
        configPath = nil
        try super.tearDownWithError()
    }

    func testDefaultsAreDisabled() {
        // No file on disk -> defaults, notifications OFF.
        let settings = NotificationSettings.load(path: configPath)
        XCTAssertFalse(settings.enabled)
        XCTAssertTrue(settings.events.turnComplete)
        XCTAssertTrue(settings.events.needsInput)
        XCTAssertTrue(settings.events.failed)
        XCTAssertTrue(settings.channels.desktop)
        XCTAssertTrue(settings.channels.sound)
        XCTAssertFalse(settings.channels.bell)
        XCTAssertTrue(settings.onlyWhenUnfocused)
        XCTAssertEqual(settings.minTurnSeconds, 0)
        XCTAssertFalse(settings.summary.enabled)
        XCTAssertEqual(settings.summary.model, "auto")
        XCTAssertEqual(NotificationSettings.read(path: configPath), .missing)
    }

    func testReadDistinguishesMeasuredDisabledFromInvalidAndUnreadableSettings() throws {
        try NotificationSettings.update(path: configPath) { $0.enabled = false }
        XCTAssertEqual(NotificationSettings.read(path: configPath), .available(NotificationSettings()))
        try Data("invalid".utf8).write(to: URL(fileURLWithPath: configPath))
        XCTAssertEqual(NotificationSettings.read(path: configPath), .malformed)
        XCTAssertFalse(NotificationSettings.load(path: configPath).enabled)
        // Opening a directory as a config document is a real read failure, not a missing preference.
        guard case .unreadable(let domain, let code) = NotificationSettings.read(path: tempDir) else {
            return XCTFail("The unreadable control must preserve its read failure")
        }
        XCTAssertFalse(domain.isEmpty)
        XCTAssertNotEqual(code, 0)
    }

    func testRoundTrip() throws {
        try NotificationSettings.update(path: configPath) { settings in
            settings.enabled = true
            settings.events.turnComplete = false
            settings.channels.bell = true
            settings.onlyWhenUnfocused = false
            settings.minTurnSeconds = 12
            settings.summary.enabled = true
            settings.summary.model = "haiku"
        }

        let reloaded = NotificationSettings.load(path: configPath)
        XCTAssertTrue(reloaded.enabled)
        XCTAssertFalse(reloaded.events.turnComplete)
        XCTAssertTrue(reloaded.events.needsInput)
        XCTAssertTrue(reloaded.channels.bell)
        XCTAssertFalse(reloaded.onlyWhenUnfocused)
        XCTAssertEqual(reloaded.minTurnSeconds, 12)
        XCTAssertTrue(reloaded.summary.enabled)
        XCTAssertEqual(reloaded.summary.model, "haiku")
    }

    func testUpdatePreservesSiblingKeys() throws {
        // Seed a root document that already has a `tui` sibling key (as PR1 writes).
        let seed: [String: Any] = [
            "tui": ["theme": "dark", "width": 120],
            "someOther": true
        ]
        let data = try JSONSerialization.data(withJSONObject: seed)
        try data.write(to: URL(fileURLWithPath: configPath))

        try NotificationSettings.update(path: configPath) { settings in
            settings.enabled = true
        }

        let raw = try Data(contentsOf: URL(fileURLWithPath: configPath))
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let tui = try XCTUnwrap(root["tui"] as? [String: Any])
        XCTAssertEqual(tui["theme"] as? String, "dark")
        XCTAssertEqual(tui["width"] as? Int, 120)
        XCTAssertEqual(root["someOther"] as? Bool, true)
        let notifications = try XCTUnwrap(root["notifications"] as? [String: Any])
        XCTAssertEqual(notifications["enabled"] as? Bool, true)
    }

    func testLockPathMatchesRustProtocol() {
        XCTAssertEqual(
            BurinConfigFile.lockPath(for: configPath),
            configPath + ".lock"
        )
    }

    func testTypedUpdatePreservesUnknownFieldsInsideTypedSubtree() throws {
        let seed: [String: Any] = [
            "notifications": [
                "enabled": false,
                "futureTopLevel": ["exact": [1, 2]],
                "channels": [
                    "desktop": true,
                    "futureNested": "keep"
                ]
            ]
        ]
        try JSONSerialization.data(withJSONObject: seed)
            .write(to: URL(fileURLWithPath: configPath))

        try NotificationSettings.update(path: configPath) {
            $0.enabled = true
            $0.channels.bell = true
        }

        let data = try Data(contentsOf: URL(fileURLWithPath: configPath))
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let notifications = try XCTUnwrap(root["notifications"] as? [String: Any])
        let channels = try XCTUnwrap(notifications["channels"] as? [String: Any])
        XCTAssertEqual(notifications["enabled"] as? Bool, true)
        XCTAssertEqual(notifications["onlyWhenUnfocused"] as? Bool, true)
        XCTAssertEqual(channels["bell"] as? Bool, true)
        XCTAssertEqual(channels["sound"] as? Bool, true)
        XCTAssertEqual(notifications["futureTopLevel"] as? [String: [Int]], ["exact": [1, 2]])
        XCTAssertEqual(channels["futureNested"] as? String, "keep")
    }

    func testTypedDeltaPreservesUnknownArrayFieldsAndRemovesKnownOptionals() throws {
        struct Known: Codable {
            var changed: Bool
            var removed: String?
        }
        struct Item: Codable {
            var changed: Bool
        }
        struct FutureConfig: Codable {
            var known: Known
            var items: [Item]
        }
        let seed: [String: Any] = [
            "future": [
                "known": ["changed": false, "removed": "old", "future": "keep"],
                "items": [["changed": false, "future": 42]]
            ]
        ]
        try JSONSerialization.data(withJSONObject: seed)
            .write(to: URL(fileURLWithPath: configPath))

        _ = try BurinConfigFile.update(
            path: configPath,
            keyPath: ["future"],
            defaultValue: FutureConfig(
                known: Known(changed: false, removed: nil),
                items: []
            )
        ) { config in
            config.known.changed = true
            config.known.removed = nil
            config.items[0].changed = true
        }

        let data = try Data(contentsOf: URL(fileURLWithPath: configPath))
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let future = try XCTUnwrap(root["future"] as? [String: Any])
        let known = try XCTUnwrap(future["known"] as? [String: Any])
        let items = try XCTUnwrap(future["items"] as? [[String: Any]])
        XCTAssertEqual(known["changed"] as? Bool, true)
        XCTAssertNil(known["removed"])
        XCTAssertEqual(known["future"] as? String, "keep")
        XCTAssertEqual(items[0]["changed"] as? Bool, true)
        XCTAssertEqual(items[0]["future"] as? Int, 42)
    }

    func testTypedDeltaPreservesUnchangedArrayEdgesAcrossLengthChanges() throws {
        struct Item: Codable {
            var id: String
        }
        struct FutureConfig: Codable {
            var items: [Item]
        }
        let cases = [
            (before: ["a", "b"], after: ["a", "b", "c"]),
            (before: ["a", "b"], after: ["a", "x", "b"]),
            (before: ["a", "x", "b"], after: ["a", "b"])
        ]

        for testCase in cases {
            let rawItems = testCase.before.enumerated().map { index, id in
                ["id": id, "future": index + 1] as [String: Any]
            }
            let seed = ["future": ["items": rawItems]]
            try JSONSerialization.data(withJSONObject: seed)
                .write(to: URL(fileURLWithPath: configPath))
            _ = try BurinConfigFile.update(
                path: configPath,
                keyPath: ["future"],
                defaultValue: FutureConfig(items: [])
            ) { config in
                config.items = testCase.after.map(Item.init(id:))
            }

            let data = try Data(contentsOf: URL(fileURLWithPath: configPath))
            let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let future = try XCTUnwrap(root["future"] as? [String: Any])
            let items = try XCTUnwrap(future["items"] as? [[String: Any]])
            XCTAssertEqual(items.compactMap { $0["id"] as? String }, testCase.after)
            for id in Set(testCase.before).intersection(testCase.after) {
                let beforeIndex = try XCTUnwrap(testCase.before.firstIndex(of: id))
                let item = try XCTUnwrap(items.first { $0["id"] as? String == id })
                XCTAssertEqual(item["future"] as? Int, beforeIndex + 1)
            }
        }
    }

    #if !os(Windows)
    func testAtomicWriteCreatesSecureFileAndPreservesExistingMode() throws {
        try NotificationSettings.update(path: configPath) { $0.enabled = true }
        var attributes = try FileManager.default.attributesOfItem(atPath: configPath)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: configPath)
        try NotificationSettings.update(path: configPath) { $0.enabled = false }
        attributes = try FileManager.default.attributesOfItem(atPath: configPath)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o640)
    }
    #endif

    func testMalformedRootReturnsTypedErrorAndPreservesBytes() throws {
        let before = Data("{ not valid json".utf8)
        try before.write(to: URL(fileURLWithPath: configPath))

        XCTAssertThrowsError(
            try NotificationSettings.update(path: configPath) { $0.enabled = true }
        ) { error in
            guard case BurinConfigFileError.invalidRoot = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: configPath)), before)
    }

    func testEmptySubtreePathReturnsTypedError() {
        XCTAssertThrowsError(
            try BurinConfigFile.update(
                path: configPath,
                keyPath: [],
                defaultValue: NotificationSettings(),
                { _ in }
            )
        ) { error in
            guard case BurinConfigFileError.invalidSubtree = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: configPath))
    }

    func testLockOpenFailureReturnsTypedErrorAndPreservesBytes() throws {
        let before = Data("{\"unrelated\":true}\n".utf8)
        try before.write(to: URL(fileURLWithPath: configPath))
        try FileManager.default.createDirectory(
            atPath: configPath + ".lock",
            withIntermediateDirectories: false
        )

        XCTAssertThrowsError(
            try NotificationSettings.update(path: configPath) { $0.enabled = true }
        ) { error in
            guard case BurinConfigFileError.acquireLock = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: configPath)), before)
    }

    func testInjectedReplaceFailurePreservesDocumentAndCleansTemp() throws {
        let before = Data("{\"unrelated\":true}\n".utf8)
        try before.write(to: URL(fileURLWithPath: configPath))

        XCTAssertThrowsError(
            try BurinConfigFile.update(
                path: configPath,
                keyPath: ["notifications"],
                defaultValue: NotificationSettings(),
                atomicReplace: { _, _ in throw InjectedFailure.replace },
                { settings in settings.enabled = true }
            )
        )
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: configPath)), before)
        let entries = try FileManager.default.contentsOfDirectory(atPath: tempDir)
        XCTAssertFalse(entries.contains { $0.contains(".tmp-") })
    }

    func testLenientDecodingOfPartialBlock() throws {
        // A `notifications` block with only a couple of keys should fill the
        // rest from defaults rather than failing.
        let seed: [String: Any] = [
            "notifications": [
                "enabled": true,
                "events": ["needsInput": false]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: seed)
        try data.write(to: URL(fileURLWithPath: configPath))

        let settings = NotificationSettings.load(path: configPath)
        XCTAssertTrue(settings.enabled)
        XCTAssertFalse(settings.events.needsInput)
        // Missing keys fall back to defaults.
        XCTAssertTrue(settings.events.turnComplete)
        XCTAssertTrue(settings.events.failed)
        XCTAssertTrue(settings.onlyWhenUnfocused)
    }

    func testShouldNotifyWhenDisabledSuppressesEverything() {
        let settings = NotificationSettings(enabled: false)
        XCTAssertFalse(settings.shouldNotify(event: .turnComplete, isActive: false))
        XCTAssertFalse(settings.shouldNotify(event: .needsInput, isActive: false))
        XCTAssertFalse(settings.shouldNotify(event: .failed, isActive: false))
    }

    func testShouldNotifyFocusGatingForTurnComplete() {
        let settings = NotificationSettings(enabled: true, onlyWhenUnfocused: true)
        // Suppressed while the IDE is the foreground app.
        XCTAssertFalse(settings.shouldNotify(event: .turnComplete, isActive: true))
        XCTAssertFalse(settings.shouldNotify(event: .failed, isActive: true))
        // Fires when the IDE is in the background.
        XCTAssertTrue(settings.shouldNotify(event: .turnComplete, isActive: false))
        XCTAssertTrue(settings.shouldNotify(event: .failed, isActive: false))
    }

    func testShouldNotifyNeedsInputIgnoresFocus() {
        let settings = NotificationSettings(enabled: true, onlyWhenUnfocused: true)
        XCTAssertTrue(settings.shouldNotify(event: .needsInput, isActive: true))
        XCTAssertTrue(settings.shouldNotify(event: .needsInput, isActive: false))
    }

    func testShouldNotifyHonorsPerEventFlag() {
        var settings = NotificationSettings(enabled: true, onlyWhenUnfocused: false)
        settings.events.turnComplete = false
        XCTAssertFalse(settings.shouldNotify(event: .turnComplete, isActive: false))
        XCTAssertTrue(settings.shouldNotify(event: .failed, isActive: false))
    }

    func testFocusGateDisabledFiresWhenActive() {
        let settings = NotificationSettings(enabled: true, onlyWhenUnfocused: false)
        XCTAssertTrue(settings.shouldNotify(event: .turnComplete, isActive: true))
    }

    // MARK: - minTurnSeconds floor (mirrors Rust `passes_min_turn`)

    func testPassesMinTurnFloorAndNeedsInputExemption() {
        let settings = NotificationSettings(enabled: true, minTurnSeconds: 10)
        // Below the floor -> suppressed; at/above -> passes (`>=`).
        XCTAssertFalse(settings.passesMinTurn(event: .turnComplete, elapsedSeconds: 5))
        XCTAssertTrue(settings.passesMinTurn(event: .turnComplete, elapsedSeconds: 10))
        XCTAssertTrue(settings.passesMinTurn(event: .failed, elapsedSeconds: 30))
        // needsInput ignores the floor entirely.
        XCTAssertTrue(settings.passesMinTurn(event: .needsInput, elapsedSeconds: 0))
        // A zero floor disables the gate.
        let noFloor = NotificationSettings(enabled: true, minTurnSeconds: 0)
        XCTAssertTrue(noFloor.passesMinTurn(event: .turnComplete, elapsedSeconds: 0))
    }

    // MARK: - Cross-language schema drift guard

    /// The shared fixture (`Resources/notifications-config.fixture.json`) sets
    /// EVERY field to a non-default value and is decoded by BOTH hosts. If the
    /// Swift schema drifts from the fixture (or from the Rust twin that reads the
    /// same file), this round-trip fails until the two are re-synced.
    func testSharedFixtureRoundTripsEveryFieldToNonDefaults() throws {
        let settings = NotificationSettings.load(path: Self.sharedFixturePath())
        XCTAssertTrue(settings.enabled)
        XCTAssertFalse(settings.events.turnComplete)
        XCTAssertFalse(settings.events.needsInput)
        XCTAssertFalse(settings.events.failed)
        XCTAssertFalse(settings.channels.desktop)
        XCTAssertFalse(settings.channels.sound)
        XCTAssertTrue(settings.channels.bell)
        XCTAssertFalse(settings.onlyWhenUnfocused)
        XCTAssertEqual(settings.minTurnSeconds, 42)
        XCTAssertTrue(settings.summary.enabled)
        XCTAssertEqual(settings.summary.model, "sonnet")
    }

    /// Absolute path to the committed cross-language fixture, resolved from this
    /// test file's location so it works regardless of the working directory.
    private static func sharedFixturePath() -> String {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        dir.deleteLastPathComponent() // Tests/BurinCoreTests -> Tests
        dir.deleteLastPathComponent() // Tests -> repo root
        return dir
            .appendingPathComponent("Sources/BurinCore/Resources/notifications-config.fixture.json")
            .path
    }

    private enum InjectedFailure: Error {
        case replace
    }
}
