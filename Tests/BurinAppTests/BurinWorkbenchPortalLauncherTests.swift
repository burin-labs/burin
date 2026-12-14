import XCTest
@testable import BurinApp

final class BurinWorkbenchPortalLauncherTests: XCTestCase {

    private var originalEnv: String?

    override func setUp() {
        super.setUp()
        originalEnv = ProcessInfo.processInfo.environment["BURIN_PORTAL_URL"]
    }

    override func tearDown() {
        if let originalEnv = originalEnv {
            setenv("BURIN_PORTAL_URL", originalEnv, 1)
        } else {
            unsetenv("BURIN_PORTAL_URL")
        }
        super.tearDown()
    }

    func testDefaultBaseURLIsLocalhost() {
        unsetenv("BURIN_PORTAL_URL")
        XCTAssertEqual(BurinWorkbenchPortalLauncher.baseURL.absoluteString, "http://127.0.0.1:4175")
    }

    func testEnvOverrideBaseURL() {
        setenv("BURIN_PORTAL_URL", "http://example.com:8080", 1)
        XCTAssertEqual(BurinWorkbenchPortalLauncher.baseURL.absoluteString, "http://example.com:8080")
    }

    func testSessionsURLAppendsPath() {
        unsetenv("BURIN_PORTAL_URL")
        XCTAssertEqual(
            BurinWorkbenchPortalLauncher.sessionsURL().absoluteString,
            "http://127.0.0.1:4175/sessions"
        )
    }

    func testSessionBreakdownURLEncodesSegments() {
        unsetenv("BURIN_PORTAL_URL")
        let url = BurinWorkbenchPortalLauncher.sessionBreakdownURL(
            project: "burin code",
            sessionId: "abc/def"
        )
        XCTAssertEqual(url?.absoluteString, "http://127.0.0.1:4175/sessions/burin%20code/abc%2Fdef")

        let plain = BurinWorkbenchPortalLauncher.sessionBreakdownURL(
            project: "burin-code",
            sessionId: "11111111"
        )
        XCTAssertEqual(plain?.absoluteString, "http://127.0.0.1:4175/sessions/burin-code/11111111")
    }
}
