import XCTest
import BurinCore
@testable import BurinApp
import AcceptanceSupport

@MainActor
final class ConversationManagerSkillCatalogTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "ConversationManagerSkillCatalogTests-\(UUID().uuidString)"
        defaults = TestUserDefaults.suite(suiteName)!
    }

    override func tearDown() async throws {
        defaults = nil
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        suiteName = nil
        try await super.tearDown()
    }

    func testSkillExplainCatalogEntriesOmitBodiesButKeepMetadata() throws {
        let root = try makeTemporaryDirectory("skills-explain-compact")
        let skillDir = URL(fileURLWithPath: root, isDirectory: true)
            .appendingPathComponent(".burin/skills/heavy", isDirectory: true)
        try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
        let heavyBody = String(repeating: "This paragraph should never enter /skills explain input.\n", count: 2000)
        try """
        ---
        name: heavy
        description: Large project-local skill
        when-to-use: Task mentions heavy workflow.
        allowed-tools: ["read", "search"]
        paths: ["heavy/**"]
        ---

        \(heavyBody)
        """.write(to: skillDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

        let manager = ConversationManager(
            defaults: defaults,
            workspaceTrustResolver: ConversationManagerTrustTestSupport.resolver(trustedRoots: [root])
        )
        manager.projectRoot = root

        let compact = try XCTUnwrap(
            manager.skillCatalogEntries(for: root, includeBody: false)
                .first { $0.asDict?["name"]?.asString == "heavy" }?
                .asDict
        )
        XCTAssertNil(compact["body"])
        XCTAssertEqual(compact["description"]?.asString, "Large project-local skill")
        XCTAssertEqual(compact["when_to_use"]?.asString, "Task mentions heavy workflow.")
        XCTAssertEqual(compact["paths"]?.asList?.first?.asString, "heavy/**")

        let full = try XCTUnwrap(
            manager.skillCatalogEntries(for: root)
                .first { $0.asDict?["name"]?.asString == "heavy" }?
                .asDict
        )
        XCTAssertTrue(full["body"]?.asString.contains("This paragraph should never enter") == true)
    }

    func testSkillsHelpAdvertisesDirectExplainTaskText() throws {
        let manager = ConversationManager(defaults: defaults)

        manager.handleSkillsCommand("/skills help")
        let help = try XCTUnwrap(manager.entries.last?.text)

        XCTAssertTrue(help.contains("explain [--task <text>|<text>]"))
        XCTAssertTrue(help.contains("dogfood [--headless-probe]"))
    }

    func testSkillsDogfoodOptionsMatchSharedPipelineInput() throws {
        let request = try ConversationManager.skillsDogfoodRequest(from: [
            "/skills",
            "dogfood",
            "--headless-probe",
            "--headless-binary",
            "target/debug/burin",
            "--fixture=zsh-worktree-agent-rules",
            "--skill",
            "zsh-scripting",
            "--timeout-seconds=240",
            "--repeat",
            "2"
        ])

        let input = try XCTUnwrap(request.pipelineInput(projectRoot: "/tmp/project").asDict)
        XCTAssertEqual(input["action"]?.asString, "dogfood")
        XCTAssertEqual(input["output_format"]?.asString, "text")
        XCTAssertEqual(input["project_root"]?.asString, "/tmp/project")
        XCTAssertEqual(input["headless_probe"]?.asBool, true)
        XCTAssertEqual(input["live_headless"]?.asBool, false)
        XCTAssertEqual(input["headless_binary"]?.asString, "target/debug/burin")
        XCTAssertEqual(input["fixture"]?.asString, "zsh-worktree-agent-rules")
        XCTAssertEqual(input["skill_name"]?.asString, "zsh-scripting")
        XCTAssertEqual(input["timeout_seconds"]?.asInt, 240)
        XCTAssertEqual(input["repeat"]?.asInt, 2)
        XCTAssertEqual(request.pipelineTimeout, 285)
    }

    func testSkillsDogfoodLiveProbeRequiresModel() throws {
        XCTAssertThrowsError(
            try ConversationManager.skillsDogfoodRequest(from: ["/skills", "dogfood", "--live-headless"])
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("--live-headless requires --model"))
            XCTAssertTrue(error.localizedDescription.contains("Usage: /skills"))
        }
    }

    private func makeTemporaryDirectory(_ name: String) throws -> String {
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("ConversationManagerSkillCatalogTests-\(UUID().uuidString)-\(name)")
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        return (path as NSString).standardizingPath
    }
}
