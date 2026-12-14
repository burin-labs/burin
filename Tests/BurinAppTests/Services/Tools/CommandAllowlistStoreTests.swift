import Foundation
import XCTest
import AcceptanceSupport
import BurinCore
@testable import BurinApp

@MainActor
final class CommandAllowlistStoreTests: XCTestCase {
    func testExplicitPreapprovalsPersistAndResetInTheirOwnDefaults() throws {
        let name = "command-preapprovals-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestUserDefaults.suite(name))
        defer { TestUserDefaults.deleteSuite(named: name) }
        let key = HarnHostServer.commandAllowlistDefaultsKey
        defaults.set(["git"], forKey: key)
        let store = CommandAllowlistStore(defaults: defaults)
        XCTAssertEqual(store.allowedCommands, ["git"])
        store.allowedCommands = ["git", "cargo"]
        XCTAssertEqual(CommandAllowlistStore(defaults: defaults).allowedCommands, ["git", "cargo"])
        store.resetToDefaults()
        XCTAssertEqual(defaults.stringArray(forKey: key), [])
    }
}
