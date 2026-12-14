import Foundation
import XCTest
@testable import BurinCore

final class LaunchSurfaceVisibilityTests: XCTestCase {
    private func flags(enabling surfaces: Set<LaunchSurface> = []) throws -> FeatureFlags {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let overlay = Dictionary(uniqueKeysWithValues: surfaces.map { ($0.flagKey, true) })
        try JSONSerialization.data(withJSONObject: overlay).write(to: root.appendingPathComponent("flags.local.json"))
        return FeatureFlags(basePath: { root })
    }

    func testDefaultOffAndExplicitDogfoodUseTheSameReader() throws {
        let off = try flags()
        let on = try flags(enabling: Set(LaunchSurface.allCases))
        XCTAssertEqual(LaunchSurface.allCases.count, 6)
        for surface in LaunchSurface.allCases {
            XCTAssertFalse(off.isVisible(surface), surface.rawValue)
            XCTAssertTrue(on.isVisible(surface), surface.rawValue)
        }
        XCTAssertFalse(off.isNotificationVisible(Notification.Name("burin.openHarnNotebook")))
        XCTAssertTrue(on.isNotificationVisible(Notification.Name("burin.openHarnNotebook")))
        XCTAssertTrue(off.isNotificationVisible(Notification.Name("burin.saveFile")))
        XCTAssertEqual(LaunchSurfaceWindow.ipadCompanion.rawValue, "burin.companion")
    }

    func testHiddenCommandCannotBeDiscoveredOrDispatchedAndDogfoodRestoresIt() async throws {
        actor Invocations {
            var count = 0
            func record() { count += 1 }
        }
        let calls = Invocations()
        let off = SlashCommandRegistry(flags: try flags())
        let on = SlashCommandRegistry(flags: try flags(enabling: [.flagConsole]))
        let command = SlashCommandRegistry.Command(
            name: "/flags", description: "Flags", usage: "/flags", category: .model, dispatchClass: .instantConfig
        )
        for registry in [off, on] {
            registry.register(command) { _ in await calls.record() }
        }
        XCTAssertNil(off.command(named: "/flags"))
        XCTAssertTrue(off.suggestedCommands(matching: "/flags").isEmpty)
        XCTAssertFalse(off.renderHelp().contains("/flags"))
        let denied = await off.dispatch("/flags")
        XCTAssertFalse(denied)
        let zero = await calls.count
        XCTAssertEqual(zero, 0)
        XCTAssertNotNil(on.command(named: "/flags"))
        XCTAssertTrue(on.renderHelp().contains("/flags"))
        let allowed = await on.dispatch("/flags")
        XCTAssertTrue(allowed)
        let one = await calls.count
        XCTAssertEqual(one, 1)
    }
}
