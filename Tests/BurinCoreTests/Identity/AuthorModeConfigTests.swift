//
//  AuthorModeConfigTests.swift
//  BurinCoreTests
//

@testable import BurinCore
import XCTest

final class AuthorModeConfigTests: XCTestCase {
    private var root: String!

    override func setUp() {
        super.setUp()
        root = NSTemporaryDirectory() + "author-mode-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: root)
        super.tearDown()
    }

    func testMissingFileIsHumanByDefault() {
        let config = AuthorModeConfigStore.load(projectRoot: root)
        XCTAssertEqual(config.mode, .human)
        XCTAssertEqual(config.agent, .default)
    }

    func testNilProjectRootIsDefault() {
        XCTAssertEqual(AuthorModeConfigStore.load(projectRoot: nil), .default)
    }

    func testParsesBotMode() {
        let config = AuthorModeConfigStore.parse(toml: """
        [author]
        mode = "bot"
        """)
        XCTAssertEqual(config.mode, .bot)
    }

    func testUnknownModeFallsBackToHuman() {
        let config = AuthorModeConfigStore.parse(toml: """
        [author]
        mode = "robot"
        """)
        XCTAssertEqual(config.mode, .human)
    }

    func testMalformedTomlIsDefault() {
        XCTAssertEqual(AuthorModeConfigStore.parse(toml: "this is = = not toml ["), .default)
    }

    func testAgentIdentityOverride() {
        let config = AuthorModeConfigStore.parse(toml: """
        [author]
        mode = "human"

        [author.agent]
        name = "Acme Bot"
        email = "bot@acme.example"
        login = "acme-bot[bot]"
        """)
        XCTAssertEqual(config.agent.name, "Acme Bot")
        XCTAssertEqual(config.agent.email, "bot@acme.example")
        XCTAssertEqual(config.agent.login, "acme-bot[bot]")
    }

    func testTheFolderNamesItsAgentOnceItIsTrusted() throws {
        let named = AuthorModeConfig(
            mode: .bot,
            agent: AuthorAgentIdentity(name: "Acme Bot", email: "bot@acme.example", login: "acme-bot[bot]")
        )
        try AuthorModeConfigStore.save(named, projectRoot: root)

        let before = AuthorModeConfigStore.forCommit(projectRoot: root)
        XCTAssertEqual(before.mode, .bot, "the mode the person chose stays")
        XCTAssertEqual(before.agent, .default)

        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root)
        XCTAssertEqual(AuthorModeConfigStore.forCommit(projectRoot: root), named)
    }

    func testSaveThenLoadRoundTrips() throws {
        let config = AuthorModeConfig(mode: .bot)
        try AuthorModeConfigStore.save(config, projectRoot: root)

        let path = (root as NSString).appendingPathComponent(AuthorModeConfigStore.relativePath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertEqual(AuthorModeConfigStore.load(projectRoot: root), config)
    }

    func testSaveOmitsDefaultAgentSection() throws {
        try AuthorModeConfigStore.save(AuthorModeConfig(mode: .human), projectRoot: root)
        let path = (root as NSString).appendingPathComponent(AuthorModeConfigStore.relativePath)
        let source = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(source.contains("mode = \"human\""))
        XCTAssertFalse(source.contains("[author.agent]"))
    }

    func testSaveAndLoadCustomAgentRoundTrips() throws {
        let config = AuthorModeConfig(
            mode: .bot,
            agent: AuthorAgentIdentity(name: "Acme Bot", email: "bot@acme.example", login: "acme-bot[bot]")
        )
        try AuthorModeConfigStore.save(config, projectRoot: root)
        XCTAssertEqual(AuthorModeConfigStore.load(projectRoot: root), config)
    }
}
