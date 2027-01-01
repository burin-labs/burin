import XCTest
@testable import BurinCore

final class AgentSettingsTests: XCTestCase {
    private var tempDir: String!
    private var configPath: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = NSTemporaryDirectory() + "AgentSettingsTests-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        configPath = (tempDir as NSString).appendingPathComponent("config.json")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: tempDir)
        tempDir = nil
        configPath = nil
        try super.tearDownWithError()
    }

    func testDefaultsEnableTerminalWrapup() {
        // No file on disk -> defaults, wrap-up ON.
        let settings = AgentSettings.load(path: configPath)
        XCTAssertTrue(settings.terminalWrapupEnabled)
    }

    func testAbsentAgentBlockDefaultsOn() throws {
        let json = "{ \"tui\": { \"session\": {} } }"
        try json.write(toFile: configPath, atomically: true, encoding: .utf8)
        XCTAssertTrue(AgentSettings.load(path: configPath).terminalWrapupEnabled)
    }

    func testMalformedFileDefaultsOn() throws {
        try "{ not json".write(toFile: configPath, atomically: true, encoding: .utf8)
        XCTAssertTrue(AgentSettings.load(path: configPath).terminalWrapupEnabled)
    }

    func testExplicitOptOutIsReadAsOff() throws {
        let json = "{ \"agent\": { \"terminalWrapup\": { \"enabled\": false } } }"
        try json.write(toFile: configPath, atomically: true, encoding: .utf8)
        XCTAssertFalse(AgentSettings.load(path: configPath).terminalWrapupEnabled)
    }

    func testRoundTripPersistsAgentBlockAndPreservesSiblings() throws {
        // Seed a sibling block that must survive the merge.
        let seed = "{ \"tui\": { \"session\": { \"model\": \"x\" } } }"
        try seed.write(toFile: configPath, atomically: true, encoding: .utf8)

        try AgentSettings.update(path: configPath) { settings in
            settings.terminalWrapup.enabled = false
        }

        // Reloads as off, and the sibling `tui` block is untouched.
        XCTAssertFalse(AgentSettings.load(path: configPath).terminalWrapupEnabled)
        let data = try Data(contentsOf: URL(fileURLWithPath: configPath))
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let tui = try XCTUnwrap(root["tui"] as? [String: Any])
        let session = try XCTUnwrap(tui["session"] as? [String: Any])
        XCTAssertEqual(session["model"] as? String, "x")
    }

    /// Other agents' personal rules files load only on an explicit opt-in, and
    /// the host delivers the choice to the pipeline under its contract name.
    func testUserRulesIncludeOtherAgentsDefaultsOffAndReachesThePipeline() throws {
        XCTAssertEqual(AgentSettings().pipelineInputFields["user_rules_include_other_agents"], false)
        let json = "{ \"agent\": { \"userRules\": { \"includeOtherAgents\": true } } }"
        try json.write(toFile: configPath, atomically: true, encoding: .utf8)
        let settings = AgentSettings.load(path: configPath)
        XCTAssertTrue(settings.userRules.includeOtherAgents)
        XCTAssertEqual(settings.pipelineInputFields["user_rules_include_other_agents"], true)
    }

    func testCamelCaseWireShape() throws {
        var settings = AgentSettings()
        settings.terminalWrapup.enabled = false
        settings.spendingLimits = .init(maxCostUsd: 100, maxTokens: 50_000)
        let data = try JSONEncoder().encode(settings)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let wrapup = try XCTUnwrap(object["terminalWrapup"] as? [String: Any])
        XCTAssertEqual(wrapup["enabled"] as? Bool, false)
        let limits = try XCTUnwrap(object["spendingLimits"] as? [String: Any])
        XCTAssertEqual((limits["maxCostUsd"] as? NSNumber)?.doubleValue, 100)
        XCTAssertEqual((limits["maxTokens"] as? NSNumber)?.uint64Value, 50_000)
    }

    func testSpendingLimitsDecodeAndNormalizeInvalidValues() throws {
        let json = """
            { "agent": { "spendingLimits": { "maxCostUsd": -1, "maxTokens": 0 } } }
            """
        try json.write(toFile: configPath, atomically: true, encoding: .utf8)
        let limits = AgentSettings.load(path: configPath).spendingLimits.normalized
        XCTAssertNil(limits.maxCostUsd)
        XCTAssertNil(limits.maxTokens)
    }

    /// bc#8376. The Swift twin of `absent_settings_arm_the_default_cost_ceiling`
    /// in the TUI's `agent_config` tests: a machine with no `agent` block still
    /// runs under a ceiling. Fails on the pre-fix code, where absence meant no
    /// ceiling.
    func testAbsentSettingsResolveToTheDefaultCostCeiling() throws {
        let resolved = AgentSettings().spendingLimits.resolved
        XCTAssertEqual(resolved.maxCostUsd, AgentSettings.defaultMaxCostUsd)
        XCTAssertNil(resolved.maxTokens)

        try "{}".write(toFile: configPath, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            AgentSettings.load(path: configPath).spendingLimits.resolved.maxCostUsd,
            AgentSettings.defaultMaxCostUsd
        )
    }

    /// The negative control: an explicit opt-out reports an absent ceiling in
    /// every dimension, never a fabricated number.
    func testExplicitOptOutResolvesToNoCeiling() throws {
        let json = """
            { "agent": { "spendingLimits": { "enabled": false, "maxCostUsd": 12.5, "maxTokens": 500 } } }
            """
        try json.write(toFile: configPath, atomically: true, encoding: .utf8)
        let resolved = AgentSettings.load(path: configPath).spendingLimits.resolved
        XCTAssertNil(resolved.maxCostUsd)
        XCTAssertNil(resolved.maxTokens)
    }

    /// The Mac app's settings row writes one value at a time. The file it makes
    /// is `Tests/Fixtures/config-spending-limit-from-mac.json`, which the
    /// terminal app's `agent_config` test reads too.
    func testSavingTheLimitChangesNothingElseInTheSharedFile() throws {
        let fixtures = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures")
        func object(at path: String) throws -> NSDictionary {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? NSDictionary)
        }
        let seed = """
            { "agent": { "later": true, "spendingLimits": { "maxCostUsd": null, "maxTokens": 500, "later": [1] } },
              "tui": { "session": { "model": "x" } } }
            """
        try seed.write(toFile: configPath, atomically: true, encoding: .utf8)
        try AgentSettings.saveMaxCostUsd(2.5, path: configPath)
        XCTAssertEqual(
            try object(at: configPath),
            try object(at: fixtures.appendingPathComponent("config-spending-limit-from-mac.json").path)
        )
        let limited = AgentSettings.load(path: configPath).spendingLimits.resolved
        XCTAssertEqual(limited.maxCostUsd, 2.5)
        XCTAssertEqual(limited.maxTokens, 500)

        try AgentSettings.saveSpendingLimitsEnabled(false, path: configPath)
        XCTAssertNil(AgentSettings.load(path: configPath).spendingLimits.resolved.maxCostUsd)
        try AgentSettings.saveSpendingLimitsEnabled(true, path: configPath)
        XCTAssertEqual(AgentSettings.load(path: configPath).spendingLimits.resolved, limited)
    }

    func testAWrittenCeilingWinsOverTheProductDefault() throws {
        let json = """
            { "agent": { "spendingLimits": { "maxCostUsd": 0.25 } } }
            """
        try json.write(toFile: configPath, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            AgentSettings.load(path: configPath).spendingLimits.resolved.maxCostUsd,
            0.25
        )
    }

    /// An unusable persisted value falls back to the armed default, not to an
    /// uncapped session.
    func testAnInvalidWrittenCeilingFallsBackToTheDefaultNotToNoCeiling() throws {
        let json = """
            { "agent": { "spendingLimits": { "maxCostUsd": -1 } } }
            """
        try json.write(toFile: configPath, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            AgentSettings.load(path: configPath).spendingLimits.resolved.maxCostUsd,
            AgentSettings.defaultMaxCostUsd
        )
    }

    /// The two surfaces must answer to the SAME number. `spec/config-schema.json`
    /// is the registry both are held to, so read the default back out of it
    /// rather than restating it here.
    func testTheSwiftDefaultMatchesTheSharedConfigRegistry() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let schemaURL = repoRoot
            .appendingPathComponent("spec")
            .appendingPathComponent("config-schema.json")
        let data = try Data(contentsOf: schemaURL)
        let root = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let blocks = try XCTUnwrap(root["blocks"] as? [[String: Any]])
        let agentBlock = try XCTUnwrap(blocks.first { $0["key"] as? String == "agent" })
        let keys = try XCTUnwrap(agentBlock["keys"] as? [[String: Any]])
        let costKey = try XCTUnwrap(
            keys.first { $0["path"] as? String == "agent.spendingLimits.maxCostUsd" }
        )
        let registryDefault = try XCTUnwrap((costKey["default"] as? NSNumber)?.doubleValue)
        XCTAssertEqual(registryDefault, AgentSettings.defaultMaxCostUsd)
    }
}
