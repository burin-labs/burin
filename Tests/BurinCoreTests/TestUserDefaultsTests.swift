import AcceptanceSupport
import Foundation
import XCTest

/// bc#10785: the preferences daemon writes an emptied suite back to disk a
/// moment after its plist is deleted, so a test suite must never be written.
final class TestUserDefaultsTests: XCTestCase {
    #if os(macOS)
    func testASuiteLeavesNoPlistBehind() throws {
        let name = "TestUserDefaultsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestUserDefaults.suite(name))
        defaults.set("value", forKey: "key")
        defaults.set(true, forKey: "flag")
        defaults.synchronize()
        TestUserDefaults.deleteSuite(named: name)

        // A real suite's file reappears within about two seconds of being deleted.
        Thread.sleep(forTimeInterval: 3)
        let path = NSHomeDirectory() + "/Library/Preferences/\(name).plist"
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "the suite wrote \(path)")
    }
    #endif

    func testANameIsOneSuiteUntilItIsDeleted() throws {
        let name = "TestUserDefaultsTests-\(UUID().uuidString)"
        let siblingName = "TestUserDefaultsTests-\(UUID().uuidString)"
        defer { TestUserDefaults.deleteSuite(named: siblingName) }
        let defaults = try XCTUnwrap(TestUserDefaults.suite(name))
        let sibling = try XCTUnwrap(TestUserDefaults.suite(siblingName))
        defaults.register(defaults: ["registered": 7])
        defaults.set(3, forKey: "count")
        sibling.set("sibling", forKey: "marker")

        let reopened = try XCTUnwrap(TestUserDefaults.suite(name))
        XCTAssertEqual(reopened.integer(forKey: "count"), 3)
        XCTAssertEqual(reopened.integer(forKey: "registered"), 7)
        XCTAssertNil(reopened.string(forKey: "marker"))

        TestUserDefaults.deleteSuite(named: name)

        XCTAssertNil(try XCTUnwrap(TestUserDefaults.suite(name)).object(forKey: "count"))
        XCTAssertEqual(sibling.string(forKey: "marker"), "sibling")
    }
}
