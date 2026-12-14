import XCTest
@testable import BurinApp
import AcceptanceSupport

final class DispatcherModeTests: XCTestCase {
    func testEnvironmentFlagEnablesDispatcherMode() {
        let defaults = TestUserDefaults.suite("DispatcherModeTests.env.\(UUID().uuidString)")!
        XCTAssertTrue(
            DispatcherModeSettings.isEnabled(
                defaults: defaults,
                environment: [DispatcherModeSettings.environmentKey: "1"]
            )
        )
    }

    func testUserDefaultEnablesDispatcherModeWithoutEnvironmentFlag() {
        let defaults = TestUserDefaults.suite("DispatcherModeTests.defaults.\(UUID().uuidString)")!
        defaults.set(true, forKey: DispatcherModeSettings.enabledDefaultsKey)

        XCTAssertTrue(
            DispatcherModeSettings.isEnabled(
                defaults: defaults,
                environment: [:]
            )
        )
    }

    func testRoutingDecisionDecodesSnakeCasePayload() throws {
        let payload = """
        {
          "decision": "continue",
          "target_session_id": "11111111-1111-1111-1111-111111111111",
          "title": "Fix Swift bridge",
          "reason": "summary match",
          "alternatives_considered": ["Fix Swift bridge", "Website"]
        }
        """

        let decision = try JSONDecoder().decode(
            DispatcherRoutingDecision.self,
            from: Data(payload.utf8)
        )

        XCTAssertEqual(decision.decision, .continue)
        XCTAssertEqual(decision.targetSessionId?.uuidString, "11111111-1111-1111-1111-111111111111")
        XCTAssertEqual(decision.title, "Fix Swift bridge")
        XCTAssertEqual(decision.alternativesConsidered, ["Fix Swift bridge", "Website"])
    }
}
