import AppKit
import XCTest
@testable import BurinApp
import BurinCore

@MainActor
final class LaunchSurfaceWindowTests: XCTestCase {
    func testHiddenWindowCannotOpenAndExplicitDogfoodOpensGeneratedIdentity() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let overlay = root.appendingPathComponent("flags.local.json")
        try Data("{\"launch.ipadCompanion\":false}".utf8).write(to: overlay)
        let off = FeatureFlags(basePath: { root })
        let before = NSApplication.shared.windows.count
        XCTAssertFalse(CompanionWindow.open(flags: off))
        XCTAssertEqual(NSApplication.shared.windows.count, before)
        try Data("{\"launch.ipadCompanion\":true}".utf8).write(to: overlay)
        let on = FeatureFlags(basePath: { root })
        XCTAssertTrue(CompanionWindow.open(flags: on))
        let window = try XCTUnwrap(CompanionWindow.window)
        XCTAssertEqual(window.identifier?.rawValue, LaunchSurfaceWindow.ipadCompanion.rawValue)
        XCTAssertTrue(window.isVisible)
        window.close()
    }
}
