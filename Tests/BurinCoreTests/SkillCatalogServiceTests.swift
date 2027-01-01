import XCTest
@testable import BurinCore

final class SkillCatalogServiceTests: XCTestCase {

    private var projectRoot: URL!
    private var userHome: URL!
    private var bundledRoot: URL!

    override func setUpWithError() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("burin-skill-catalog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        projectRoot = base.appendingPathComponent("project", isDirectory: true)
        // Trust is stored under the folder's real path, so the folder has to exist first.
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: projectRoot.path)
        userHome = base.appendingPathComponent("home", isDirectory: true)
        bundledRoot = base.appendingPathComponent("bundled", isDirectory: true)

        // Burin builtin (bundled) skill.
        try writeSkill(
            dir: bundledRoot.appendingPathComponent("node-cli-folder", isDirectory: true),
            frontmatter: """
            name: node-cli
            description: Scaffolds a Node CLI
            license: MIT
            compatibility: [opencode, claude-code]
            metadata:
              short-description: Node CLI
              priority: 2
              experimental: true
              labels:
                - cli
                - node
            when-to-use: User wants a Node CLI.
            allowed-tools: [run, edit, look]
            paths: [package.json, src/**/*.ts]
            mcp: [docs]
            requires-mcp:
              - github
            user-invocable: false
            disable-model-invocation: true
            """,
            body: "Use this skill to bootstrap a Node CLI project."
        )

        // Claude project skill (e.g. analyze-burin-feedback).
        try writeSkill(
            dir: projectRoot.appendingPathComponent(".claude/skills/analyze-feedback", isDirectory: true),
            frontmatter: "name: analyze-feedback\ndescription: \"Inspect .feedback.jsonl + transcript and propose improvements\"",
            body: "Walk the corpus and propose pipeline improvements."
        )

        // Claude user skill (global).
        try writeSkill(
            dir: userHome.appendingPathComponent(".claude/skills/global-helper", isDirectory: true),
            frontmatter: "name: global-helper\ndescription: A helper available everywhere",
            body: "Anywhere you need this."
        )

        try writeSkill(
            dir: projectRoot.appendingPathComponent(".codex/skills/project-review", isDirectory: true),
            frontmatter: "name: project-review\ndescription: Review this project",
            body: "Follow the project review workflow."
        )

        try writeSkill(
            dir: userHome.appendingPathComponent(".codex/skills/user-review", isDirectory: true),
            frontmatter: "name: user-review\ndescription: Review any project",
            body: "Follow the user review workflow."
        )

        // Skill directory without SKILL.md should be ignored.
        try FileManager.default.createDirectory(
            at: bundledRoot.appendingPathComponent("empty-skill", isDirectory: true),
            withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        WorkspaceTrustStore.shared.forget(projectRoot: projectRoot.path)
        try? FileManager.default.removeItem(at: projectRoot.deletingLastPathComponent())
    }

    private func writeSkill(dir: URL, frontmatter: String, body: String) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let content = "---\n\(frontmatter)\n---\n\n\(body)\n"
        try content.write(to: dir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    }

    private func makeService() -> SkillCatalogService {
        SkillCatalogService(
            projectRoot: { [projectRoot] in projectRoot! },
            userHome: { [userHome] in userHome! },
            bundledRoot: { [bundledRoot] in bundledRoot },
            burinUserDirectory: { [userHome] in userHome!.appendingPathComponent(".burin", isDirectory: true) }
        )
    }

    func testAFoldersSkillsAreListedOnceItIsTrusted() {
        WorkspaceTrustStore.shared.forget(projectRoot: projectRoot.path)
        let before = Set(makeService().enumerate().map(\.id))
        XCTAssertFalse(before.contains("claude-project:analyze-feedback"))
        XCTAssertFalse(before.contains("codex-project:project-review"))
        XCTAssertTrue(before.contains("claude-user:global-helper"), "a person's own skills stay listed")
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: projectRoot.path)
        XCTAssertTrue(makeService().enumerate().map(\.id).contains("claude-project:analyze-feedback"))
    }

    func testEnumeratesSkillsFromEverySource() {
        let entries = makeService().enumerate()
        let ids = Set(entries.map(\.id))
        XCTAssertTrue(ids.contains("burin:node-cli"))
        XCTAssertTrue(ids.contains("claude-project:analyze-feedback"))
        XCTAssertTrue(ids.contains("claude-user:global-helper"))
        XCTAssertTrue(ids.contains("codex-project:project-review"))
        XCTAssertTrue(ids.contains("codex-user:user-review"))
        let catalog = SkillCatalog(service: makeService())
        let snapshot = catalog.snapshot(projectRoot: projectRoot.path, workspaceTrust: .trusted)
        XCTAssertEqual(Set(snapshot.map(\.name)), Set(entries.map(\.name)))
    }

    func testSummaryComesFromFrontmatterDescription() {
        let entries = makeService().enumerate()
        let analyze = entries.first { $0.name == "analyze-feedback" }
        XCTAssertEqual(analyze?.summary, "Inspect .feedback.jsonl + transcript and propose improvements")
    }

    func testParsesFrontmatterMetadata() throws {
        let node = try XCTUnwrap(makeService().enumerate().first { $0.name == "node-cli" })
        XCTAssertEqual(node.id, "burin:node-cli")
        XCTAssertEqual(node.summary, "Scaffolds a Node CLI")
        XCTAssertEqual(node.description, "Scaffolds a Node CLI")
        XCTAssertEqual(node.body, "Use this skill to bootstrap a Node CLI project.")
        XCTAssertEqual(node.license, "MIT")
        XCTAssertEqual(node.compatibility, ["opencode", "claude-code"])
        XCTAssertEqual(node.metadata["short-description"], .string("Node CLI"))
        XCTAssertEqual(node.metadata["priority"], .number(2))
        XCTAssertEqual(node.metadata["experimental"], .bool(true))
        XCTAssertEqual(node.metadata["labels"], .array([.string("cli"), .string("node")]))
        XCTAssertEqual(node.whenToUse, "User wants a Node CLI.")
        XCTAssertEqual(node.allowedTools, ["run", "edit", "look"])
        XCTAssertEqual(node.paths, ["package.json", "src/**/*.ts"])
        XCTAssertEqual(node.mcp, ["docs"])
        XCTAssertEqual(node.requiresMCP, ["github"])
        XCTAssertFalse(node.userInvocable)
        XCTAssertTrue(node.disableModelInvocation)
    }

    func testSkipsDirectoriesWithoutSkillMd() {
        let entries = makeService().enumerate()
        XCTAssertFalse(entries.contains { $0.name == "empty-skill" })
    }

    func testProjectSkillsRootCannotRedirectDiscoveryIntoTheUserHome() throws {
        let root = projectRoot.appendingPathComponent(".agents")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("skills"),
            withDestinationURL: userHome.appendingPathComponent(".claude/skills")
        )
        let helper = try XCTUnwrap(makeService().enumerate().first { $0.name == "global-helper" })
        XCTAssertEqual(helper.source, .claudeUser)
    }

    func testProjectSkillWithSymlinkedSkillMdEscapingRootIsRejected() throws {
        // An out-of-tree secret the malicious symlink targets.
        let secret = projectRoot.deletingLastPathComponent().appendingPathComponent("secret.txt")
        try "TOP SECRET".write(to: secret, atomically: true, encoding: .utf8)

        // A project skill dir whose SKILL.md is a symlink pointing at the secret.
        let evilDir = projectRoot.appendingPathComponent(".claude/skills/evil", isDirectory: true)
        try FileManager.default.createDirectory(at: evilDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: evilDir.appendingPathComponent("SKILL.md"),
            withDestinationURL: secret
        )

        let entries = makeService().enumerate()
        XCTAssertFalse(
            entries.contains { $0.name == "evil" },
            "a project SKILL.md that symlinks outside the skills root must not be enumerated"
        )
        // The legitimate in-tree project skill is still discovered.
        XCTAssertTrue(entries.contains { $0.id == "claude-project:analyze-feedback" })
    }

    func testProjectSkillDirectorySymlinkEscapingRootIsRejected() throws {
        // A real skill dir living outside the project entirely.
        let outsideDir = projectRoot.deletingLastPathComponent()
            .appendingPathComponent("outside-skill", isDirectory: true)
        try writeSkill(dir: outsideDir, frontmatter: "name: outside\ndescription: x", body: "y")

        // A symlinked skill dir inside the project pointing at it.
        let skillsRoot = projectRoot.appendingPathComponent(".claude/skills", isDirectory: true)
        try FileManager.default.createDirectory(at: skillsRoot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: skillsRoot.appendingPathComponent("linked"),
            withDestinationURL: outsideDir
        )

        let entries = makeService().enumerate()
        XCTAssertFalse(
            entries.contains { $0.name == "outside" },
            "a project skill dir symlinked out of the skills root must not be enumerated"
        )
        let snapshot = SkillCatalog(service: makeService()).snapshot(projectRoot: projectRoot.path, workspaceTrust: .trusted)
        XCTAssertFalse(snapshot.contains { $0.name == "outside" })
        XCTAssertTrue(snapshot.contains { $0.name == "analyze-feedback" })
        try FileManager.default.createSymbolicLink(
            at: userHome.appendingPathComponent(".claude/skills/linked"), withDestinationURL: outsideDir
        )
        XCTAssertTrue(makeService().enumerate().contains { $0.name == "outside" })
        XCTAssertTrue(SkillCatalog(service: makeService()).snapshot(projectRoot: projectRoot.path, workspaceTrust: .trusted)
            .contains { $0.name == "outside" })
    }

    func testUserScopedSymlinkedSkillMdIsStillAllowed() throws {
        // User/home sources intentionally support symlinked skills, so the
        // containment check must NOT apply there: the same shape that is
        // rejected for a project source is followed for a user source.
        let shared = userHome.deletingLastPathComponent().appendingPathComponent("user-shared.md")
        try "---\nname: shared\ndescription: A shared user skill\n---\n\nbody\n"
            .write(to: shared, atomically: true, encoding: .utf8)

        let dir = userHome.appendingPathComponent(".claude/skills/shared", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: dir.appendingPathComponent("SKILL.md"),
            withDestinationURL: shared
        )

        let entries = makeService().enumerate()
        XCTAssertTrue(
            entries.contains { $0.name == "shared" },
            "a user-scoped symlinked SKILL.md is followed — symlinks are a supported user workflow"
        )
    }

    func testLookupById() {
        let entry = makeService().lookup(id: "claude-project:analyze-feedback")
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.source, .claudeProject)
    }

    func testNameCollisionResolvesProjectOverUserOverBundled() throws {
        // Same skill name authored in all three tiers with distinct bodies.
        try writeSkill(
            dir: bundledRoot.appendingPathComponent("deploy", isDirectory: true),
            frontmatter: "name: deploy\ndescription: bundled deploy",
            body: "Bundled body."
        )
        try writeSkill(
            dir: userHome.appendingPathComponent(".claude/skills/deploy", isDirectory: true),
            frontmatter: "name: deploy\ndescription: user deploy",
            body: "User body."
        )
        try writeSkill(
            dir: projectRoot.appendingPathComponent(".claude/skills/deploy", isDirectory: true),
            frontmatter: "name: deploy\ndescription: project deploy",
            body: "Project body."
        )

        let deploys = makeService().enumerate().filter { $0.name == "deploy" }
        XCTAssertEqual(deploys.count, 1, "one entry per name after precedence collapse")
        XCTAssertEqual(deploys.first?.source, .claudeProject)
        XCTAssertEqual(deploys.first?.summary, "project deploy")
        let catalog = SkillCatalog(service: makeService())
        let trusted = catalog.snapshot(projectRoot: projectRoot.path, workspaceTrust: .trusted)
        XCTAssertEqual(trusted.first { $0.name == "deploy" }?.body, "Project body.")
        let untrusted = catalog.snapshot(projectRoot: projectRoot.path, workspaceTrust: .untrusted)
        XCTAssertEqual(untrusted.first { $0.name == "deploy" }?.body, "User body.")
        XCTAssertFalse(untrusted.contains { $0.name == "project-review" || $0.name == "analyze-feedback" })
        XCTAssertTrue(untrusted.contains { $0.name == "user-review" })
        try writeSkill(
            dir: projectRoot.appendingPathComponent(".claude/skills/deploy", isDirectory: true),
            frontmatter: "name: [invalid",
            body: "Malformed project skill."
        )
        XCTAssertEqual(catalog.snapshot(projectRoot: projectRoot.path, workspaceTrust: .trusted)
            .first { $0.name == "deploy" }?.body, "User body.")
        XCTAssertEqual(makeService().enumerate().first { $0.name == "deploy" }?.body, "User body.")
    }

    func testNameCollisionResolvesUserOverBundledWhenNoProject() throws {
        try writeSkill(
            dir: bundledRoot.appendingPathComponent("deploy", isDirectory: true),
            frontmatter: "name: deploy\ndescription: bundled deploy",
            body: "Bundled body."
        )
        try writeSkill(
            dir: userHome.appendingPathComponent(".burin/skills/deploy", isDirectory: true),
            frontmatter: "name: deploy\ndescription: user deploy",
            body: "User body."
        )
        let deploys = makeService().enumerate().filter { $0.name == "deploy" }
        XCTAssertEqual(deploys.count, 1)
        XCTAssertEqual(deploys.first?.source, .burinUser)
        XCTAssertEqual(deploys.first?.summary, "user deploy")
    }

    func testBurinUserSkillsUseConfiguredBurinDirectory() throws {
        let customBurin = userHome.deletingLastPathComponent()
            .appendingPathComponent("custom-burin-home", isDirectory: true)
        try writeSkill(
            dir: customBurin.appendingPathComponent("skills/custom", isDirectory: true),
            frontmatter: "name: custom\ndescription: custom BURIN_HOME skill",
            body: "Custom body."
        )
        try writeSkill(
            dir: userHome.appendingPathComponent(".burin/skills/legacy", isDirectory: true),
            frontmatter: "name: legacy\ndescription: ordinary home skill",
            body: "Legacy body."
        )
        try writeSkill(
            dir: userHome.appendingPathComponent(".agents/skills/cross-tool", isDirectory: true),
            frontmatter: "name: cross-tool\ndescription: ordinary home cross-tool skill",
            body: "Cross-tool body."
        )

        let service = SkillCatalogService(
            projectRoot: { [projectRoot] in projectRoot! },
            userHome: { [userHome] in userHome! },
            bundledRoot: { nil },
            burinUserDirectory: { customBurin }
        )
        let ids = Set(service.enumerate().map(\.id))
        XCTAssertTrue(ids.contains("burin-user:custom"))
        XCTAssertFalse(ids.contains("burin-user:legacy"))
        XCTAssertTrue(ids.contains("agents-user:cross-tool"))
    }

    func testSameTierCollisionPrefersAgentsRootOverToolSpecificRoots() throws {
        try writeSkill(
            dir: projectRoot.appendingPathComponent(".claude/skills/deploy", isDirectory: true),
            frontmatter: "name: deploy\ndescription: claude project deploy",
            body: "Claude body."
        )
        try writeSkill(
            dir: projectRoot.appendingPathComponent(".opencode/skills/deploy", isDirectory: true),
            frontmatter: "name: deploy\ndescription: opencode project deploy",
            body: "OpenCode body."
        )
        try writeSkill(
            dir: projectRoot.appendingPathComponent(".agents/skills/deploy", isDirectory: true),
            frontmatter: "name: deploy\ndescription: agents project deploy",
            body: "Agents body."
        )
        try writeSkill(
            dir: userHome.appendingPathComponent(".claude/skills/ship", isDirectory: true),
            frontmatter: "name: ship\ndescription: claude user ship",
            body: "Claude body."
        )
        try writeSkill(
            dir: userHome.appendingPathComponent(".config/opencode/skills/ship", isDirectory: true),
            frontmatter: "name: ship\ndescription: opencode user ship",
            body: "OpenCode body."
        )
        try writeSkill(
            dir: userHome.appendingPathComponent(".agents/skills/ship", isDirectory: true),
            frontmatter: "name: ship\ndescription: agents user ship",
            body: "Agents body."
        )

        let entries = makeService().enumerate()
        let deploys = entries.filter { $0.name == "deploy" }
        XCTAssertEqual(deploys.count, 1)
        XCTAssertEqual(deploys.first?.source, .agentsProject)
        XCTAssertEqual(deploys.first?.summary, "agents project deploy")

        let ships = entries.filter { $0.name == "ship" }
        XCTAssertEqual(ships.count, 1)
        XCTAssertEqual(ships.first?.source, .agentsUser)
        XCTAssertEqual(ships.first?.summary, "agents user ship")
        let snapshot = SkillCatalog(service: makeService()).snapshot(projectRoot: projectRoot.path, workspaceTrust: .trusted)
        XCTAssertEqual(snapshot.first { $0.name == "deploy" }?.description, "agents project deploy")
        XCTAssertEqual(snapshot.first { $0.name == "ship" }?.description, "agents user ship")
    }

    func testDiscoversAgentskillsAndOpenCodeRoots() throws {
        // Cross-tool agentskills.io + OpenCode skill roots so a user who
        // installed skills via another agent sees them in Burin without
        // re-symlinking.
        try writeSkill(
            dir: projectRoot.appendingPathComponent(".agents/skills/proj-tool", isDirectory: true),
            frontmatter: "name: proj-tool\ndescription: Project agents skill",
            body: "Project body."
        )
        try writeSkill(
            dir: projectRoot.appendingPathComponent(".opencode/skills/oc-project", isDirectory: true),
            frontmatter: "name: oc-project\ndescription: Project OpenCode skill",
            body: "OpenCode project body."
        )
        try writeSkill(
            dir: userHome.appendingPathComponent(".agents/skills/cross-tool", isDirectory: true),
            frontmatter: "name: cross-tool\ndescription: Cross-tool skill",
            body: "Cross body."
        )
        try writeSkill(
            dir: userHome.appendingPathComponent(".config/opencode/skills/oc-skill", isDirectory: true),
            frontmatter: "name: oc-skill\ndescription: OpenCode skill",
            body: "OpenCode body."
        )
        let ids = Set(makeService().enumerate().map(\.id))
        XCTAssertTrue(ids.contains("agents-project:proj-tool"))
        XCTAssertTrue(ids.contains("opencode-project:oc-project"))
        XCTAssertTrue(ids.contains("agents-user:cross-tool"))
        XCTAssertTrue(ids.contains("opencode-user:oc-skill"))
    }
}
