import XCTest
@testable import BurinCore

final class SessionIdentityTests: XCTestCase {
    func testNativeProjectionReachesTheSharedDerivation() {
        let canonical = "018f9e2a-7c41-7b3e-9f1a-2b6c4d5e6f70"
        let identity = SessionIdentity(canonical: canonical)
        XCTAssertEqual(identity.canonical, canonical)
        XCTAssertEqual(identity.short, "qphb2198")
        XCTAssertEqual(identity.short.count, SessionIdentity.shortIDLength)
        XCTAssertEqual(SessionIdentity.shortID(for: canonical.replacingOccurrences(of: "-", with: "")), identity.short)
        XCTAssertEqual(SessionIdentity.shortID(for: "sess-1").count, SessionIdentity.shortIDLength)
    }
}
