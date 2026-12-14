import XCTest
import BurinCore
@testable import BurinApp

/// Tests the slash-command surface built on top of `SkillCatalog`.
/// Commands are authored as `.burin/skills/<name>/SKILL.md` files with
/// the `user-invocable: true` frontmatter flag (the default).
@MainActor
final class CustomCommandTests: XCTestCase {

    private func writeSkill(root: String, name: String, body: String) throws {
        let dir = (root as NSString).appendingPathComponent(".burin/skills/\(name)")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let skillFile = (dir as NSString).appendingPathComponent("SKILL.md")
        try body.write(toFile: skillFile, atomically: true, encoding: .utf8)
    }

    func testLoadsUserInvocableSkillAsCommand() throws {
        let tempDir = NSTemporaryDirectory() + "burin-cmd-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tempDir) }

        try writeSkill(root: tempDir, name: "deploy", body: """
        ---
        name: deploy
        description: Deploy the app to production
        category: Command
        user-invocable: true
        ---

        Run the deployment pipeline.
        1. Run tests
        2. Build
        3. Deploy
        """)

        let service = CustomCommandService.shared
        service.loadCommands(projectRoot: tempDir, workspaceTrust: .trusted)

        let cmd = service.command(named: "deploy")
        XCTAssertNotNil(cmd)
        XCTAssertEqual(cmd?.name, "deploy")
        XCTAssertEqual(cmd?.description, "Deploy the app to production")
        XCTAssertTrue(cmd?.body.contains("Run the deployment pipeline") ?? false)
    }

    func testResolvesPositionalArguments() throws {
        let tempDir = NSTemporaryDirectory() + "burin-cmd-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tempDir) }

        try writeSkill(root: tempDir, name: "greet", body: """
        ---
        name: greet
        description: Greet someone
        category: Command
        ---

        Hello $1, welcome to $2! Full args: $ARGUMENTS.
        """)

        let service = CustomCommandService.shared
        service.loadCommands(projectRoot: tempDir, workspaceTrust: .trusted)
        let cmd = try XCTUnwrap(service.command(named: "greet"))

        let resolved = service.resolve(command: cmd, arguments: ["Jessica", "Burin"])
        XCTAssertEqual(resolved.trimmingCharacters(in: .whitespacesAndNewlines),
                       "Hello Jessica, welcome to Burin! Full args: Jessica Burin.")
    }

    func testCommandLookupByName() {
        let service = CustomCommandService.shared
        XCTAssertNil(service.command(named: "nonexistent-command-xyz"))
    }

    func testInvalidSkillDoesNotBlockValidOnes() throws {
        let tempDir = NSTemporaryDirectory() + "burin-cmd-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tempDir) }

        try writeSkill(root: tempDir, name: "review", body: """
        ---
        name: review
        description: Review the diff
        category: Command
        ---

        Review the current changes.
        """)

        try writeSkill(root: tempDir, name: "plain", body: "Plain Markdown command.\n")
        try writeSkill(root: tempDir, name: "broken", body: "---\nname: [unfinished\n---\n")

        let service = CustomCommandService.shared
        service.loadCommands(projectRoot: tempDir, workspaceTrust: .trusted)

        XCTAssertNotNil(service.command(named: "review"))
        XCTAssertEqual(service.command(named: "plain")?.body, "Plain Markdown command.")
        XCTAssertNil(service.command(named: "broken"))
    }
}
