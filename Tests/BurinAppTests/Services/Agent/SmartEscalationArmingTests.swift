import XCTest
@testable import BurinApp
@testable import BurinCore

/// `SmartEscalationArming` decides how many provider credentials the host
/// declares at `session/new`, and declaring one means staging a keychain item —
/// a system authorization dialog apiece (bc#6609). It has to agree with the
/// owner of the real decision, `smart_escalation_enabled` in
/// `pipelines/lib/runtime/smart-escalation.harn` over
/// `stop_policy_resolved_variant` / `escalation_target_configured` in
/// `pipelines/lib/host/feature-flags.harn`.
///
/// Every case below is that predicate's truth table. Disagreeing in the armed
/// direction costs a run of dialogs; disagreeing in the unarmed direction would
/// leave the ladder unable to escalate, which is why the unarmed cases are the
/// ones stated most narrowly.
final class SmartEscalationArmingTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = URL(
            fileURLWithPath: NSTemporaryDirectory(),
            isDirectory: true
        ).appendingPathComponent("BurinEscalationArming_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    // MARK: - The default: nothing configured

    /// The solo floor. This is the case the whole change exists for: a default
    /// install stages one credential, not one per provider the machine holds.
    func testUnarmedWithNoFlagAndNoConfiguredTarget() throws {
        XCTAssertFalse(
            SmartEscalationArming.isArmed(
                smartModelID: nil,
                featureFlags: try flags(stopPolicy: nil),
                environment: [:]
            )
        )
    }

    // MARK: - The explicit flag wins outright

    func testArmedWhenStopPolicyFlagSelectsEscalation() throws {
        XCTAssertTrue(
            SmartEscalationArming.isArmed(
                smartModelID: nil,
                featureFlags: try flags(stopPolicy: "escalate_single"),
                environment: [:]
            )
        )
    }

    /// An explicit variant beats a configured target, matching
    /// `stop_policy_resolved_variant`'s "explicit always wins, including an
    /// explicit `off` ablation arm".
    func testExplicitOffBeatsAConfiguredTarget() throws {
        XCTAssertFalse(
            SmartEscalationArming.isArmed(
                smartModelID: "some/frontier-model",
                featureFlags: try flags(stopPolicy: "off"),
                environment: [SmartEscalationArming.environmentSwitchKey: "1"]
            )
        )
    }

    /// A variant the stop-decision seam does not treat as escalating is not
    /// escalation, so it does not buy the candidate fan-out either.
    func testUnarmedForANonEscalatingExplicitVariant() throws {
        XCTAssertFalse(
            SmartEscalationArming.isArmed(
                smartModelID: nil,
                featureFlags: try flags(stopPolicy: "reverify"),
                environment: [:]
            )
        )
    }

    // MARK: - Absent flag: a configured target arms it

    func testArmedByAPinnedSmartModel() throws {
        XCTAssertTrue(
            SmartEscalationArming.isArmed(
                smartModelID: "some/frontier-model",
                featureFlags: try flags(stopPolicy: nil),
                environment: [:]
            )
        )
    }

    func testWhitespaceOnlySmartModelIsNotATarget() throws {
        XCTAssertFalse(
            SmartEscalationArming.isArmed(
                smartModelID: "   ",
                featureFlags: try flags(stopPolicy: nil),
                environment: [:]
            )
        )
    }

    /// Normalization must match `smart_escalation_env_truthy`: `1`/`true`/
    /// `yes`/`on`, case- and whitespace-insensitive.
    func testEnvironmentSwitchTruthinessMatchesHarn() throws {
        let flags = try flags(stopPolicy: nil)
        for raw in ["1", "true", "TRUE", "yes", "on", " On "] {
            XCTAssertTrue(
                SmartEscalationArming.isArmed(
                    smartModelID: nil,
                    featureFlags: flags,
                    environment: [SmartEscalationArming.environmentSwitchKey: raw]
                ),
                "\(raw.debugDescription) is truthy for Harn and must be truthy here."
            )
        }
        for raw in ["0", "false", "off", "", "maybe"] {
            XCTAssertFalse(
                SmartEscalationArming.isArmed(
                    smartModelID: nil,
                    featureFlags: flags,
                    environment: [SmartEscalationArming.environmentSwitchKey: raw]
                ),
                "\(raw.debugDescription) is not truthy for Harn and must not arm the fan-out here."
            )
        }
    }

    // MARK: - Helpers

    private func flags(stopPolicy variant: String?) throws -> FeatureFlags {
        if let variant {
            let json = """
            {
              "evaluated_at": "2026-07-03T00:00:00Z",
              "context": { "userId": "u-1", "project": "/proj", "env": "production" },
              "flags": {
                "\(SmartEscalationArming.stopPolicyFlagKey)": {
                  "variant": "\(variant)", "source": "rollout"
                }
              }
            }
            """
            try json.write(
                to: tempDir.appendingPathComponent("flags.json"),
                atomically: true,
                encoding: .utf8
            )
        }
        let now = ISO8601DateFormatter().date(from: "2026-07-03T00:05:00Z")!
        let flags = FeatureFlags(basePath: { [tempDir] in tempDir! }, now: { now })
        flags.refreshFromDisk()
        return flags
    }
}
