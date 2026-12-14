import Foundation
import XCTest
@testable import BurinCore

final class OncallCaptainConfigTests: XCTestCase {
    func testParseFullTOMLPopulatesEveryField() {
        let source = """
        enabled = true
        connector_id = "datadog"
        query = "service:burin-api status:error"
        service = "burin-api"
        delay_seconds = 900
        prompt = "Look at error spikes since the merge."
        persona_instance_id = "oncall_captain_burin"
        persona_version = "0.2.0"
        display_name = "Burin Oncall"
        escalation_target = "human:sre-burin"
        allowed_side_effects = ["external_api", "admin_merge"]
        rate_limit_max_calls = 200
        """
        let config = OncallCaptainConfigLoader.parse(toml: source)
        XCTAssertTrue(config.enabled)
        XCTAssertEqual(config.connectorId, "datadog")
        XCTAssertEqual(config.query, "service:burin-api status:error")
        XCTAssertEqual(config.service, "burin-api")
        XCTAssertEqual(config.delaySeconds, 900)
        XCTAssertEqual(config.prompt, "Look at error spikes since the merge.")
        XCTAssertEqual(config.personaInstanceID, "oncall_captain_burin")
        XCTAssertEqual(config.personaVersion, "0.2.0")
        XCTAssertEqual(config.displayName, "Burin Oncall")
        XCTAssertEqual(config.escalationTarget, "human:sre-burin")
        XCTAssertEqual(config.allowedSideEffects, ["external_api", "admin_merge"])
        XCTAssertEqual(config.rateLimitMaxCalls, 200)
    }

    func testParseAppliesDefaultsForMissingKeys() {
        let source = """
        connector_id = "render-logs"
        """
        let config = OncallCaptainConfigLoader.parse(toml: source)
        XCTAssertTrue(config.enabled)
        XCTAssertEqual(config.connectorId, "render-logs")
        XCTAssertEqual(config.query, OncallCaptainConfig.defaultQuery)
        XCTAssertEqual(config.delaySeconds, OncallCaptainConfig.defaultDelaySeconds)
        XCTAssertEqual(config.prompt, OncallCaptainConfig.defaultPrompt)
        XCTAssertEqual(config.personaVersion, OncallCaptainConfig.defaultPersonaVersion)
        XCTAssertEqual(config.escalationTarget, OncallCaptainConfig.defaultEscalationTarget)
        XCTAssertEqual(config.rateLimitMaxCalls, OncallCaptainConfig.defaultRateLimitMaxCalls)
    }

    func testEnvFallbackReadsLegacyVarsWhenFileMissing() throws {
        let env = [
            "BURIN_PR_MONITOR_LOG_CONNECTOR": "render-logs",
            "BURIN_PR_MONITOR_LOG_QUERY": "level=critical",
            "BURIN_PR_MONITOR_LOG_DELAY": "300",
            "BURIN_PR_MONITOR_LOG_SERVICE": "burin-cloud",
            "BURIN_PR_MONITOR_LOG_PROMPT": "Check criticals only."
        ]
        let tmp = try makeEmptyProjectRoot()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let config = OncallCaptainConfigLoader.load(projectRoot: tmp.path, environment: env)
        XCTAssertEqual(config.connectorId, "render-logs")
        XCTAssertEqual(config.query, "level=critical")
        XCTAssertEqual(config.delaySeconds, 300)
        XCTAssertEqual(config.service, "burin-cloud")
        XCTAssertEqual(config.prompt, "Check criticals only.")
    }

    func testProjectTOMLTakesPrecedenceOverEnv() throws {
        let tmp = try makeEmptyProjectRoot()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let configDir = tmp.appendingPathComponent(".burin/personas", isDirectory: true)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        try """
        connector_id = "datadog"
        query = "service:foo"
        """.write(
            to: configDir.appendingPathComponent("oncall_captain.toml"),
            atomically: true,
            encoding: .utf8
        )
        let env = [
            "BURIN_PR_MONITOR_LOG_CONNECTOR": "render-logs",
            "BURIN_PR_MONITOR_LOG_QUERY": "level=error"
        ]
        let config = OncallCaptainConfigLoader.load(
            projectRoot: tmp.path,
            environment: env,
            workspaceTrust: .trusted
        )
        XCTAssertEqual(config.connectorId, "datadog", "project TOML must override env vars")
        XCTAssertEqual(config.query, "service:foo")
    }

    func testProjectTOMLRequiresWorkspaceTrust() throws {
        let tmp = try makeEmptyProjectRoot()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let configDir = tmp.appendingPathComponent(".burin/personas", isDirectory: true)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        try """
        connector_id = "datadog"
        query = "service:foo"
        """.write(
            to: configDir.appendingPathComponent("oncall_captain.toml"),
            atomically: true,
            encoding: .utf8
        )
        let env = [
            "BURIN_PR_MONITOR_LOG_CONNECTOR": "render-logs",
            "BURIN_PR_MONITOR_LOG_QUERY": "level=error"
        ]

        let config = OncallCaptainConfigLoader.load(
            projectRoot: tmp.path,
            environment: env,
            workspaceTrust: .untrusted
        )

        XCTAssertEqual(config.connectorId, "render-logs")
        XCTAssertEqual(config.query, "level=error")
    }

    func testLogQueryFollowupReturnsNilWhenDisabled() {
        let config = OncallCaptainConfig(enabled: false, connectorId: "render-logs")
        XCTAssertNil(config.logQueryFollowup())
    }

    func testLogQueryFollowupReturnsNilWithoutConnector() {
        let config = OncallCaptainConfig(enabled: true, connectorId: nil)
        XCTAssertNil(config.logQueryFollowup())
    }

    func testLogQueryFollowupRoundTripsFields() {
        let config = OncallCaptainConfig(
            connectorId: "render-logs",
            query: "level=error",
            service: "burin",
            delaySeconds: 120,
            prompt: "Look for replay loops."
        )
        let followup = try? XCTUnwrap(config.logQueryFollowup())
        XCTAssertEqual(followup?.connectorId, "render-logs")
        XCTAssertEqual(followup?.query, "level=error")
        XCTAssertEqual(followup?.service, "burin")
        XCTAssertEqual(followup?.delaySeconds, 120)
        XCTAssertEqual(followup?.prompt, "Look for replay loops.")
    }

    func testResolvedPersonaInstanceIDDerivesFromProjectRoot() {
        let tmp = URL(fileURLWithPath: "/tmp/Burin Code")
        let config = OncallCaptainConfig.default
        XCTAssertEqual(config.resolvedPersonaInstanceID(projectRoot: tmp.path), "oncall_captain_burin_code")
    }

    func testResolvedPersonaInstanceIDFallsBackToDefault() {
        XCTAssertEqual(
            OncallCaptainConfig.default.resolvedPersonaInstanceID(projectRoot: nil),
            "oncall_captain_default"
        )
    }

    func testResolvedPersonaInstanceIDHonorsExplicitOverride() {
        let config = OncallCaptainConfig(personaInstanceID: "oncall_captain_v2")
        XCTAssertEqual(config.resolvedPersonaInstanceID(projectRoot: "/tmp/anything"), "oncall_captain_v2")
    }

    func testMalformedTOMLFallsBackToDefaults() {
        let config = OncallCaptainConfigLoader.parse(toml: "!!not valid toml!!")
        XCTAssertEqual(config, .default)
    }

    private func makeEmptyProjectRoot(file: StaticString = #filePath, line: UInt = #line) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-code-oncall-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
