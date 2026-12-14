import XCTest
@testable import CanvasCore
import CollaborationEngine

final class LWWRegisterTests: XCTestCase {

    func testSetUpdatesValue() {
        var reg = LWWRegister(0.0, timestamp: 1, site: "a")
        reg.set(42.0, timestamp: 2, site: "a")
        XCTAssertEqual(reg.value, 42.0)
        XCTAssertEqual(reg.timestamp, 2)
    }

    func testMergeHigherTimestampWins() {
        var local = LWWRegister("local", timestamp: 1, site: "a")
        let remote = LWWRegister("remote", timestamp: 2, site: "b")
        let adopted = local.merge(remote: remote)
        XCTAssertTrue(adopted)
        XCTAssertEqual(local.value, "remote")
    }

    func testMergeLowerTimestampLoses() {
        var local = LWWRegister("local", timestamp: 3, site: "a")
        let remote = LWWRegister("remote", timestamp: 1, site: "b")
        let adopted = local.merge(remote: remote)
        XCTAssertFalse(adopted)
        XCTAssertEqual(local.value, "local")
    }

    func testMergeSameTimestampSiteBreaksTie() {
        var local = LWWRegister("local", timestamp: 5, site: "aaa")
        let remote = LWWRegister("remote", timestamp: 5, site: "zzz")
        let adopted = local.merge(remote: remote)
        XCTAssertTrue(adopted, "Higher site ID should win tie")
        XCTAssertEqual(local.value, "remote")
    }

    func testMergeSameTimestampLowerSiteLoses() {
        var local = LWWRegister("local", timestamp: 5, site: "zzz")
        let remote = LWWRegister("remote", timestamp: 5, site: "aaa")
        let adopted = local.merge(remote: remote)
        XCTAssertFalse(adopted)
        XCTAssertEqual(local.value, "local")
    }

    func testCodableRoundTrip() throws {
        let reg = LWWRegister(3.14, timestamp: 42, site: "abc123")
        let data = try JSONEncoder().encode(reg)
        let decoded = try JSONDecoder().decode(LWWRegister<Double>.self, from: data)
        XCTAssertEqual(decoded.value, 3.14)
        XCTAssertEqual(decoded.timestamp, 42)
        XCTAssertEqual(decoded.site, "abc123")
    }

    func testBoolRegister() {
        var reg = LWWRegister(false, timestamp: 1, site: "a")
        reg.set(true, timestamp: 2, site: "a")
        XCTAssertTrue(reg.value)
    }
}
