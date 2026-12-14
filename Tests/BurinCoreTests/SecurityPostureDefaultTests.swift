import XCTest
@testable import BurinCore

/// `AgentPipelineConfig.effectiveSecurityMode` resolves the prompt-injection
/// posture from an explicit selection first, then the `security.default_posture`
/// rollout flag. All flag reads go through a tmpdir so the tests never touch the
/// developer's real `~/.burin/`.
final class SecurityPostureDefaultTests: XCTestCase {

    private var tmpdir: URL!

    override func setUpWithError() throws {
        tmpdir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("burin-secposture-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpdir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpdir)
    }

    private func flags(posture variant: String?) throws -> FeatureFlags {
        if let variant {
            let json = """
            {
              "evaluated_at": "2026-07-03T00:00:00Z",
              "context": { "userId": "u-1", "project": "/proj", "env": "production" },
              "flags": {
                "security.default_posture": { "variant": "\(variant)", "source": "rollout" }
              }
            }
            """
            try json.write(
                to: tmpdir.appendingPathComponent("flags.json"),
                atomically: true,
                encoding: .utf8
            )
        }
        let now = ISO8601DateFormatter().date(from: "2026-07-03T00:05:00Z")!
        let flags = FeatureFlags(
            basePath: { [tmpdir] in tmpdir! },
            now: { now }
        )
        flags.refreshFromDisk()
        return flags
    }

    private func config(securityMode: SecurityDetectionMode?) -> AgentPipelineConfig {
        AgentPipelineConfig(
            selectedModelId: "x",
            selectedProvider: "y",
            securityMode: securityMode
        )
    }

    func testNoSelectionAndNoFlagLeavesPostureUnset() throws {
        // Byte-identical default: no policy pushed, Harn's spotlight default stands.
        let mode = config(securityMode: nil).effectiveSecurityMode(featureFlags: try flags(posture: nil))
        XCTAssertNil(mode)
    }

    func testFlagRollsOutStrongerDefault() throws {
        XCTAssertEqual(
            config(securityMode: nil).effectiveSecurityMode(featureFlags: try flags(posture: "strict")),
            .strict
        )
        XCTAssertEqual(
            config(securityMode: nil).effectiveSecurityMode(featureFlags: try flags(posture: "local-ml")),
            .localMl
        )
        XCTAssertEqual(
            config(securityMode: nil).effectiveSecurityMode(featureFlags: try flags(posture: "spotlight")),
            .spotlight
        )
    }

    func testFlagOffOrUnknownLeavesPostureUnset() throws {
        // The `off` fallback and any unrecognized variant are "no override" — never
        // `.off`, so a misconfigured rollout flag can never strip the defenses.
        XCTAssertNil(config(securityMode: nil).effectiveSecurityMode(featureFlags: try flags(posture: "off")))
        XCTAssertNil(config(securityMode: nil).effectiveSecurityMode(featureFlags: try flags(posture: "banana")))
    }

    func testExplicitSelectionWinsOverFlag() throws {
        // An explicit user/operator choice — including opting out — always wins.
        XCTAssertEqual(
            config(securityMode: .off).effectiveSecurityMode(featureFlags: try flags(posture: "strict")),
            .off
        )
        XCTAssertEqual(
            config(securityMode: .strict).effectiveSecurityMode(featureFlags: try flags(posture: "spotlight")),
            .strict
        )
    }
}
