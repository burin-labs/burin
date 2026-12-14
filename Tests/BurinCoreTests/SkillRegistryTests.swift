import XCTest
@testable import BurinCore

/// Tests for the unified `BurinSkill` + `SkillCatalog` system that
/// replaced the old ProjectSkill + CustomCommandSkill + SkillRegistry
/// tangle. The catalog reads SKILL.md files bundled with BurinCore and
/// from `~/.burin/skills/` + `<projectRoot>/.burin/skills/` overlays.
final class SkillRegistryTests: XCTestCase {

    private func discoverSkill(_ text: String) throws -> BurinSkill? {
        let root = try makeTemporaryDirectory(prefix: "skill-registry")
        let skill = root.appendingPathComponent("fixture")
        try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
        try text.write(to: skill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        return SkillCatalogService(
            projectRoot: { root }, userHome: { root.appendingPathComponent("home") },
            bundledRoot: { root }, burinUserDirectory: { root.appendingPathComponent("burin") }
        ).skills(includeBody: true, includeProjectSources: false).first
    }

    // MARK: - SKILL.md parsing

    func testDecodeBundledShape() throws {
        let skillMd = """
        ---
        name: react-vite
        description: React single-page application powered by Vite with TypeScript.
        license: MIT
        compatibility: [opencode, claude-code]
        metadata:
          short-description: React SPA
          priority: 4
          experimental: false
          labels:
            - frontend
            - vite
        when-to-use: User wants to scaffold a React SPA with Vite and TypeScript.
        user-invocable: true
        disable-model-invocation: false
        allowed-tools: [run, edit, look]
        paths: [package.json, src/**/*.tsx]
        mcp: [docs]
        requires-mcp:
          - github
          - docs
        category: Web
        icon: bolt.fill
        estimated-minutes: 1
        tags: [react, vite, typescript, spa, web]
        suggested-open-file: src/App.tsx
        prerequisites:
          - name: Node.js
            check-command: node --version
            version-regex: v(\\d+\\.\\d+\\.\\d+)
            min-version: 18.0.0
            install-hint: brew install node
            docs-url: https://nodejs.org
            optional: false
        version-check:
          package: vite
          registry: npm
          last-known-version: 6.2.0
          last-updated: 2026-03-21
        ---

        # React + Vite project scaffolder

        Scaffold a new React + Vite project using the official `react-ts` template.
        """

        let skill = try XCTUnwrap(discoverSkill(skillMd))

        XCTAssertEqual(skill.name, "react-vite")
        XCTAssertEqual(skill.description, "React single-page application powered by Vite with TypeScript.")
        XCTAssertEqual(skill.license, "MIT")
        XCTAssertEqual(skill.compatibility, ["opencode", "claude-code"])
        XCTAssertEqual(skill.metadata["short-description"], .string("React SPA"))
        XCTAssertEqual(skill.metadata["priority"], .number(4))
        XCTAssertEqual(skill.metadata["experimental"], .bool(false))
        XCTAssertEqual(skill.metadata["labels"], .array([.string("frontend"), .string("vite")]))
        XCTAssertEqual(skill.whenToUse, "User wants to scaffold a React SPA with Vite and TypeScript.")
        XCTAssertTrue(skill.userInvocable)
        XCTAssertFalse(skill.disableModelInvocation)
        XCTAssertEqual(skill.allowedTools, ["run", "edit", "look"])
        XCTAssertEqual(skill.paths, ["package.json", "src/**/*.tsx"])
        XCTAssertEqual(skill.mcp, ["docs"])
        XCTAssertEqual(skill.requiresMCP, ["github", "docs"])
        XCTAssertEqual(skill.category, .web)
        XCTAssertEqual(skill.icon, "bolt.fill")
        XCTAssertEqual(skill.estimatedMinutes, 1)
        XCTAssertEqual(skill.tags, ["react", "vite", "typescript", "spa", "web"])
        XCTAssertEqual(skill.suggestedOpenFile, "src/App.tsx")

        XCTAssertEqual(skill.prerequisites.count, 1)
        let node = try XCTUnwrap(skill.prerequisites.first)
        XCTAssertEqual(node.name, "Node.js")
        XCTAssertEqual(node.checkCommand, "node --version")
        XCTAssertEqual(node.minVersion, "18.0.0")
        XCTAssertEqual(node.installHint, "brew install node")
        XCTAssertFalse(node.optional)

        let vc = try XCTUnwrap(skill.versionCheck)
        XCTAssertEqual(vc.package, "vite")
        XCTAssertEqual(vc.registry, "npm")
        XCTAssertEqual(vc.lastKnownVersion, "6.2.0")

        XCTAssertTrue(skill.body.contains("React + Vite project scaffolder"))
    }

    func testDecodeMinimalSKILL() throws {
        let skillMd = """
        ---
        name: hello
        description: Say hi.
        ---

        Hello, world.
        """

        let skill = try XCTUnwrap(discoverSkill(skillMd))
        XCTAssertEqual(skill.name, "hello")
        XCTAssertEqual(skill.description, "Say hi.")
        XCTAssertEqual(skill.category, .command)
        XCTAssertTrue(skill.allowedTools.isEmpty)
        XCTAssertEqual(skill.body.trimmingCharacters(in: .whitespacesAndNewlines), "Hello, world.")
    }

    func testDecodeUsesFullYAMLFrontmatter() throws {
        let skillMd = """
        ---
        name: yaml-frontmatter
        description: >-
          Analyze: repositories without a compatibility parser.
        compatibility: opencode
        metadata: {ratio: 1.5, unset: null, literal: "true"}
        allowed-tools:
          - "read:all"
          - search # Inline comments are YAML, not tool names.
        ---

        Body.
        """

        let skill = try XCTUnwrap(discoverSkill(skillMd))

        XCTAssertEqual(skill.description, "Analyze: repositories without a compatibility parser.")
        XCTAssertEqual(skill.compatibility, ["opencode"])
        XCTAssertEqual(skill.metadata["ratio"], .number(1.5))
        XCTAssertEqual(skill.metadata["unset"], .null)
        XCTAssertEqual(skill.metadata["literal"], .string("true"))
        XCTAssertEqual(skill.allowedTools, ["read:all", "search"])
    }

    func testCatalogSkipsNonMappingFrontmatter() throws {
        let skillMd = """
        ---
        - name
        - description
        ---

        Body.
        """

        XCTAssertNil(try discoverSkill(skillMd))
    }

    func testCatalogSkipsMalformedYAML() throws {
        let skillMd = """
        ---
        name: [unterminated
        ---

        Body.
        """

        XCTAssertNil(try discoverSkill(skillMd))
    }

    func testCatalogUsesFolderWhenNameIsAbsent() throws {
        let skillMd = """
        ---
        description: No name.
        ---

        Body.
        """
        XCTAssertEqual(try discoverSkill(skillMd)?.name, "fixture")
    }

    func testCatalogAcceptsPlainMarkdownWithFolderName() throws {
        XCTAssertEqual(try discoverSkill("no frontmatter here\n")?.name, "fixture")
    }

    // MARK: - Placeholder resolution

    func testResolvePlaceholders() {
        let skill = BurinSkill(
            name: "python-cli",
            description: "",
            whenToUse: nil,
            body: "",
            license: nil,
            compatibility: [],
            metadata: [:],
            allowedTools: [],
            paths: [],
            mcp: [],
            requiresMCP: [],
            disableModelInvocation: false,
            userInvocable: true,
            category: .cli,
            icon: "",
            estimatedMinutes: 1,
            tags: [],
            suggestedOpenFile: "{{projectPath}}/main.py",
            prerequisites: [],
            versionCheck: nil,
            skillDirectory: nil
        )
        let resolved = skill.resolvePlaceholders(projectName: "my-cli", parentDirectory: "/tmp/projects")
        XCTAssertEqual(resolved.projectPath, "/tmp/projects/my-cli")
        XCTAssertEqual(resolved.suggestedOpenFile, "/tmp/projects/my-cli/main.py")
    }

    // MARK: - Catalog (bundled skills)

    func testBundledSkillsLoad() {
        SkillCatalog.shared.refresh()
        let skills = SkillCatalog.shared.projectSkills()
        XCTAssertFalse(skills.isEmpty, "Expected bundled skills to load from Resources/skills/")
        XCTAssertNotNil(skills.first(where: { $0.name == "blank" }))
        XCTAssertNotNil(skills.first(where: { $0.name == "react-vite" }))
    }

    func testExploreOnlyBundledSkillIsReadScoped() {
        SkillCatalog.shared.refresh()
        let skill = SkillCatalog.shared.skill(named: "explore-only")
        XCTAssertNotNil(skill)
        XCTAssertEqual(skill?.allowedTools, ["namespace:read"])
        XCTAssertFalse(skill?.userInvocable ?? true)
    }

    func testBundledSkillsAllDecode() {
        SkillCatalog.shared.refresh()
        let skills = SkillCatalog.shared.all()
        XCTAssertFalse(skills.isEmpty)
        for skill in skills {
            XCTAssertFalse(skill.name.isEmpty, "empty name in skill: \(skill)")
            XCTAssertFalse(skill.description.isEmpty, "empty description for \(skill.name)")
        }
    }

    func testWebSkillsHaveNodePrerequisite() {
        SkillCatalog.shared.refresh()
        let webSkillNames = ["react-vite", "nextjs", "t3-stack", "express-api"]
        for name in webSkillNames {
            guard let skill = SkillCatalog.shared.skill(named: name) else {
                XCTFail("Missing expected web skill: \(name)")
                continue
            }
            XCTAssertTrue(
                skill.prerequisites.contains { $0.name.lowercased().contains("node") },
                "\(name) must declare a Node.js prerequisite"
            )
        }
    }

    func testSearchFiltersByQuery() {
        SkillCatalog.shared.refresh()
        let results = SkillCatalog.shared.search(query: "react")
        XCTAssertFalse(results.isEmpty)
        XCTAssertTrue(results.allSatisfy {
            $0.name.lowercased().contains("react") ||
            $0.description.lowercased().contains("react") ||
            $0.tags.contains { $0.lowercased().contains("react") }
        })
    }

    func testProjectClaudeSkillsLoad() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-skill-catalog-claude-\(UUID().uuidString)",
            isDirectory: true
        )
        let skillDir = root
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent("skills", isDirectory: true)
            .appendingPathComponent("learned-login-tests", isDirectory: true)
        try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
        try """
        ---
        name: learned-login-tests
        description: Learned login test workflow.
        tags: [learned]
        ---

        Prefer the existing fixture builder before adding new helpers.
        """
        .write(to: skillDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
            SkillCatalog.shared.refresh()
        }

        SkillCatalog.shared.refresh(projectRoot: root.path, workspaceTrust: .trusted)

        let skill = try XCTUnwrap(SkillCatalog.shared.skill(named: "learned-login-tests"))
        XCTAssertEqual(skill.description, "Learned login test workflow.")
        XCTAssertEqual(skill.skillDirectory?.standardizedFileURL.path, skillDir.standardizedFileURL.path)
    }

    func testMetadataSnapshotOmitsBodiesWithoutReplacingFullCache() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-skill-catalog-metadata-\(UUID().uuidString)",
            isDirectory: true
        )
        let skillDir = root
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent("skills", isDirectory: true)
            .appendingPathComponent("heavy", isDirectory: true)
        try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
        let heavyBody = String(repeating: "heavy skill body\n", count: 20_000)
        try """
        ---
        name: heavy
        description: Large project skill.
        when-to-use: Task mentions heavy.
        allowed-tools: [read, search]
        paths: [heavy/**]
        mcp: [docs]
        requires-mcp: [github]
        ---

        \(heavyBody)
        """
        .write(to: skillDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
            SkillCatalog.shared.refresh()
        }

        let metadata = SkillCatalog.shared.snapshot(
            projectRoot: root.path,
            workspaceTrust: .trusted,
            includeBody: false
        )
        let compact = try XCTUnwrap(metadata.first { $0.name == "heavy" })
        XCTAssertEqual(compact.description, "Large project skill.")
        XCTAssertEqual(compact.whenToUse, "Task mentions heavy.")
        XCTAssertEqual(compact.allowedTools, ["read", "search"])
        XCTAssertEqual(compact.paths, ["heavy/**"])
        XCTAssertEqual(compact.mcp, ["docs"])
        XCTAssertEqual(compact.requiresMCP, ["github"])
        XCTAssertTrue(compact.body.isEmpty)

        SkillCatalog.shared.refresh(projectRoot: root.path, workspaceTrust: .trusted)
        let full = try XCTUnwrap(SkillCatalog.shared.skill(named: "heavy"))
        XCTAssertTrue(full.body.contains("heavy skill body"))
    }

    func testProjectAgentsSkillsLoadWhenTrusted() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-skill-catalog-agents-\(UUID().uuidString)",
            isDirectory: true
        )
        let skillDir = root
            .appendingPathComponent(".agents", isDirectory: true)
            .appendingPathComponent("skills", isDirectory: true)
            .appendingPathComponent("repo-agent-skill", isDirectory: true)
        try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
        try """
        ---
        name: repo-agent-skill
        description: Project .agents-compatible workflow.
        when_to_use: The project installed this skill for coding agents.
        allowed_tools:
          - look
        mcp:
          - docs
        requires_mcp:
          - github
        ---

        Use the project-local agent skill.
        """
        .write(to: skillDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
            SkillCatalog.shared.refresh()
        }

        SkillCatalog.shared.refresh(projectRoot: root.path, workspaceTrust: .trusted)

        let skill = try XCTUnwrap(SkillCatalog.shared.skill(named: "repo-agent-skill"))
        XCTAssertEqual(skill.description, "Project .agents-compatible workflow.")
        XCTAssertEqual(skill.whenToUse, "The project installed this skill for coding agents.")
        XCTAssertEqual(skill.allowedTools, ["look"])
        XCTAssertEqual(skill.mcp, ["docs"])
        XCTAssertEqual(skill.requiresMCP, ["github"])
        XCTAssertEqual(skill.skillDirectory?.standardizedFileURL.path, skillDir.standardizedFileURL.path)
    }

    func testProjectOpenCodeSkillsLoadWhenTrusted() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-skill-catalog-opencode-\(UUID().uuidString)",
            isDirectory: true
        )
        let skillDir = root
            .appendingPathComponent(".opencode", isDirectory: true)
            .appendingPathComponent("skills", isDirectory: true)
            .appendingPathComponent("repo-opencode-skill", isDirectory: true)
        try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
        try """
        ---
        name: repo-opencode-skill
        description: Project OpenCode-native workflow.
        when-to-use: The project installed this skill for OpenCode-compatible agents.
        allowed-tools: [look, run]
        ---

        Use the project-local OpenCode skill.
        """
        .write(to: skillDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
            SkillCatalog.shared.refresh()
        }

        SkillCatalog.shared.refresh(projectRoot: root.path, workspaceTrust: .trusted)

        let skill = try XCTUnwrap(SkillCatalog.shared.skill(named: "repo-opencode-skill"))
        XCTAssertEqual(skill.description, "Project OpenCode-native workflow.")
        XCTAssertEqual(skill.whenToUse, "The project installed this skill for OpenCode-compatible agents.")
        XCTAssertEqual(skill.allowedTools, ["look", "run"])
        XCTAssertEqual(skill.skillDirectory?.standardizedFileURL.path, skillDir.standardizedFileURL.path)
    }

    func testProjectSkillsRequireWorkspaceTrust() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-skill-catalog-untrusted-\(UUID().uuidString)",
            isDirectory: true
        )
        let skillDir = root
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent("skills", isDirectory: true)
            .appendingPathComponent("repo-command", isDirectory: true)
        try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
        try """
        ---
        name: repo-command
        description: Repo command.
        user-invocable: true
        ---

        Run repo command.
        """
        .write(to: skillDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
            SkillCatalog.shared.refresh()
        }

        SkillCatalog.shared.refresh(projectRoot: root.path, workspaceTrust: .untrusted)

        XCTAssertNil(SkillCatalog.shared.skill(named: "repo-command"))
    }

    // MARK: - Category ordering

    func testCategoryOrdering() {
        XCTAssertLessThan(SkillCategory.web.displayOrder, SkillCategory.blank.displayOrder)
        XCTAssertLessThan(SkillCategory.cli.displayOrder, SkillCategory.command.displayOrder)
    }
}
