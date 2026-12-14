import XCTest
@testable import BurinCore

final class ExternalActionPolicyTests: XCTestCase {
    private struct PolicyCases: Decodable {
        let schema: String
        let cases: [PolicyCase]
    }

    private struct PolicyCase: Decodable {
        let id: String
        let user: ExternalActionUserPolicy
        let managed: ExternalActionManagedPolicy?
        let request: ExternalActionPolicyRequest
        let expected: ExpectedDecision
    }

    private struct ExpectedDecision: Decodable {
        let outcome: ExternalActionPolicyOutcome
        let reasonCode: String
    }

    private func request(
        environment: String = "test",
        spend: Int64? = 50_000,
        reviewPassed: Bool = false,
        assurance: String = "session"
    ) -> ExternalActionPolicyRequest {
        ExternalActionPolicyRequest(
            intentFingerprint: "sha256:fixture",
            provider: "duffel",
            capability: "flights.book",
            operation: "orders.create",
            environment: environment,
            externalSpend: spend.map { ExternalActionMoney(currency: "USD", amountMinor: $0) },
            adversarialReviewPassed: reviewPassed,
            authenticationAssurance: assurance
        )
    }

    func testSafeDefaultsRequireExactApproval() {
        let policy = ExternalActionEffectivePolicy(
            user: ExternalActionUserPolicy(),
            managed: ExternalActionManagedPolicy()
        )
        let decision = policy.evaluate(request())
        XCTAssertEqual(decision.outcome, .approvalRequired)
        XCTAssertEqual(decision.reasonCode, "approval_required")
        XCTAssertEqual(decision.grantTtlMs, 0)
    }

    func testIndependentReviewCanAuthorizeOnlyWithinTestLimit() {
        let policy = ExternalActionEffectivePolicy(
            user: ExternalActionUserPolicy(
                approvalMode: .adversarialAuto,
                testAutoLimitMinor: 100_000
            ),
            managed: ExternalActionManagedPolicy()
        )
        let allowed = policy.evaluate(request(reviewPassed: true))
        XCTAssertEqual(allowed.outcome, .authorized)
        XCTAssertEqual(allowed.authorizationMethod, "adversarial_auto")
        XCTAssertEqual(allowed.maxExternalSpend?.amountMinor, 50_000)

        let overLimit = policy.evaluate(request(spend: 100_001, reviewPassed: true))
        XCTAssertEqual(overLimit.outcome, .approvalRequired)
        XCTAssertEqual(overLimit.reasonCode, "auto_spend_limit")
    }

    func testManagedPolicyOnlyTightensUserChoice() {
        let user = ExternalActionUserPolicy(
            approvalMode: .adversarialAuto,
            liveActionsEnabled: true,
            requireBiometricForLive: false,
            liveAutoLimitMinor: 200_000
        )
        let managed = ExternalActionManagedPolicy(
            forbidAutoApproval: true,
            forbidLiveActions: true,
            policyId: "workspace-policy"
        )
        let policy = ExternalActionEffectivePolicy(user: user, managed: managed)
        let decision = policy.evaluate(request(environment: "live", reviewPassed: true))
        XCTAssertEqual(decision.outcome, .denied)
        XCTAssertEqual(decision.reasonCode, "live_disabled")
        XCTAssertEqual(decision.managedPolicyId, "workspace-policy")
        XCTAssertEqual(decision.policyEvaluations.count, 2)
        XCTAssertEqual(decision.policyEvaluations[0].layer, .userPolicy)
        XCTAssertEqual(decision.policyEvaluations[0].outcome, .allowed)
        XCTAssertEqual(decision.policyEvaluations[1].layer, .managedPolicy)
        XCTAssertEqual(decision.policyEvaluations[1].outcome, .denied)
        XCTAssertEqual(decision.policyEvaluations[1].reasonCode, "live_disabled")
    }

    func testMalformedManagedFileFailsClosed() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-external-policy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("config.json")
        let managed = directory.appendingPathComponent("managed-policy.json")
        try Data("{}".utf8).write(to: config)
        try Data("{\"externalActions\":{\"forbidAutoApproval\":\"yes\"}}".utf8).write(to: managed)

        let policy = ExternalActionEffectivePolicy.load(configURL: config, managedURL: managed)
        let decision = policy.evaluate(request())
        XCTAssertEqual(decision.outcome, .denied)
        XCTAssertEqual(decision.reasonCode, "managed_disabled")
        XCTAssertEqual(decision.managedPolicyId, "invalid-local-managed-policy")
    }

    func testUnknownManagedPolicyFieldFailsClosed() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-external-policy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("config.json")
        let managed = directory.appendingPathComponent("managed-policy.json")
        try Data("{}".utf8).write(to: config)
        try Data(#"{"externalActions":{"forbidLiveAction":true}}"#.utf8).write(to: managed)

        let policy = ExternalActionEffectivePolicy.load(configURL: config, managedURL: managed)
        let decision = policy.evaluate(request())
        XCTAssertEqual(decision.outcome, .denied)
        XCTAssertEqual(decision.reasonCode, "managed_disabled")
        XCTAssertEqual(decision.managedPolicyId, "invalid-local-managed-policy")
    }

    func testPolicyRequestDecoderRejectsUnknownFields() throws {
        let valid = #"{"intentFingerprint":"sha256:test","provider":"duffel","capability":"flights.book","operation":"orders.create","environment":"test","adversarialReviewPassed":false,"authenticationAssurance":"session"}"#
        XCTAssertNoThrow(try JSONDecoder().decode(ExternalActionPolicyRequest.self, from: Data(valid.utf8)))
        let unknown = String(valid.dropLast()) + #", "providerPayload": {}}"#
        XCTAssertThrowsError(
            try JSONDecoder().decode(ExternalActionPolicyRequest.self, from: Data(unknown.utf8))
        )
    }

    func testSharedPolicyCasesMatchNativeProjection() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/external-action-policy-cases.json")
        let cases = try JSONDecoder().decode(PolicyCases.self, from: Data(contentsOf: fixture))
        XCTAssertEqual(cases.schema, "burin.external_action_policy_cases.v1")
        XCTAssertFalse(cases.cases.isEmpty)
        for item in cases.cases {
            let policy = ExternalActionEffectivePolicy(
                user: item.user,
                managed: item.managed ?? .init()
            )
            let actual = policy.evaluate(item.request)
            XCTAssertEqual(actual.outcome, item.expected.outcome, item.id)
            XCTAssertEqual(actual.reasonCode, item.expected.reasonCode, item.id)
        }
    }
}
