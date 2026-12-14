import XCTest
@testable import BurinCore

final class ConnectedServicesSettingsTests: XCTestCase {
    func testLoadNormalizesManifestConnectorIdentifiersWithoutAHostAllowlist() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-connected-services-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("config.json")
        try Data(#"{"theme":"dark","connectedServices":{"enabled":["google_workspace","future_service","duffel","duffel"]}}"#.utf8)
            .write(to: config)

        XCTAssertEqual(
            ConnectedServicesSettings.load(configURL: config).enabled,
            [.duffel, ConnectedService(rawValue: "future_service")!, .googleWorkspace]
        )
    }

    func testMalformedConfigFailsClosedToNoServices() throws {
        let config = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-connected-services-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: config) }
        try Data(#"{"connectedServices":{"enabled":["../../unsafe"]}}"#.utf8).write(to: config)

        XCTAssertEqual(ConnectedServicesSettings.load(configURL: config), .init())
    }

    /// bc#6257: the TUI host records declines in the same subtree. Reading a
    /// config it wrote must not fail closed and silently drop every service.
    func testReadsTheDeclineListTheTUIHostWrites() throws {
        let config = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-connected-services-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: config) }
        try Data(#"{"connectedServices":{"enabled":["duffel"],"disabled":["google_workspace"]}}"#.utf8)
            .write(to: config)

        let settings = ConnectedServicesSettings.load(configURL: config)
        XCTAssertEqual(settings.enabled, [.duffel])
        XCTAssertEqual(settings.disabled, [.googleWorkspace])
    }

    func testDisablingRecordsTheChoiceRatherThanOnlyDroppingIt() throws {
        let config = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-connected-services-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: config) }
        try Data(#"{"connectedServices":{"enabled":["duffel"]}}"#.utf8).write(to: config)

        let declined = try ConnectedServicesSettings.setEnabled(.duffel, enabled: false, configURL: config)
        XCTAssertEqual(declined.enabled, [])
        XCTAssertEqual(declined.disabled, [.duffel])

        let restored = try ConnectedServicesSettings.setEnabled(.duffel, enabled: true, configURL: config)
        XCTAssertEqual(restored.enabled, [.duffel])
        XCTAssertEqual(restored.disabled, [])
    }

    func testUnknownConnectedServicesFieldFailsClosed() throws {
        let config = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-connected-services-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: config) }
        try Data(#"{"connectedServices":{"enabled":["duffel"],"autoEnable":true}}"#.utf8)
            .write(to: config)

        XCTAssertEqual(ConnectedServicesSettings.load(configURL: config), .init())
    }
}
