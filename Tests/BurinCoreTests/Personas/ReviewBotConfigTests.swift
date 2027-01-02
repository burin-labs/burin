import XCTest
@testable import BurinCore

final class ReviewBotConfigTests: XCTestCase {
    func testMissingConfigReturnsDefaults() throws {
        let tempProject = try makeTempProject()
        defer { try? FileManager.default.removeItem(at: tempProject) }
        let config = ReviewBotConfigLoader.load(projectRoot: tempProject.path)
        XCTAssertEqual(config, .default)
        XCTAssertTrue(config.enabled)
        XCTAssertTrue(config.gateOnBlocking)
        XCTAssertTrue(config.attachToBody)
        XCTAssertEqual(config.maxRounds, 1)
        XCTAssertFalse(config.dryRun)
        XCTAssertNil(config.policyPath)
        XCTAssertTrue(config.fileAllowList.isEmpty)
    }

    func testParsesAllFields() throws {
        let toml = """
        enabled = false
        gate_on_blocking = false
        attach_to_body = false
        max_rounds = 3
        dry_run = true
        policy_path = "policies/burin.json"
        file_allow_list = ["Sources/", "Tests/"]
        """
        let config = ReviewBotConfigLoader.parse(toml: toml)
        XCTAssertFalse(config.enabled)
        XCTAssertFalse(config.gateOnBlocking)
        XCTAssertFalse(config.attachToBody)
        XCTAssertEqual(config.maxRounds, 3)
        XCTAssertTrue(config.dryRun)
        XCTAssertEqual(config.policyPath, "policies/burin.json")
        XCTAssertEqual(config.fileAllowList, ["Sources/", "Tests/"])
    }

    func testMalformedTOMLFallsBackToDefaults() throws {
        let config = ReviewBotConfigLoader.parse(toml: "not = valid = toml = at all = oops")
        XCTAssertEqual(config, .default)
    }

    func testMaxRoundsClampedToMinimumOne() throws {
        let toml = "max_rounds = 0"
        let config = ReviewBotConfigLoader.parse(toml: toml)
        XCTAssertEqual(config.maxRounds, 1)
    }

    func testFilterAppliesAllowList() throws {
        let config = ReviewBotConfig(fileAllowList: ["Sources/", "Package.swift"])
        let filtered = config.filter([
            "Sources/Foo.swift",
            "Sources/Bar.swift",
            "Tests/FooTests.swift",
            "Package.swift"
        ])
        XCTAssertEqual(filtered, ["Sources/Foo.swift", "Sources/Bar.swift", "Package.swift"])
    }

    func testFilterEmptyAllowListAllowsAll() throws {
        let config = ReviewBotConfig()
        let files = ["a", "b", "c"]
        XCTAssertEqual(config.filter(files), files)
    }

    func testLoadFromFile() throws {
        let tempProject = try makeTempProject()
        defer { try? FileManager.default.removeItem(at: tempProject) }
        let burinDir = tempProject.appendingPathComponent(".burin", isDirectory: true)
        try FileManager.default.createDirectory(at: burinDir, withIntermediateDirectories: true)
        try """
        enabled = true
        gate_on_blocking = false
        max_rounds = 2
        """.write(to: burinDir.appendingPathComponent("review-bot.toml"), atomically: true, encoding: .utf8)

        XCTAssertEqual(ReviewBotConfigLoader.load(projectRoot: tempProject.path), .default)
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: tempProject.path)
        let config = ReviewBotConfigLoader.load(projectRoot: tempProject.path)
        XCTAssertTrue(config.enabled)
        XCTAssertFalse(config.gateOnBlocking)
        XCTAssertEqual(config.maxRounds, 2)
    }

    private func makeTempProject() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("review-bot-config-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
