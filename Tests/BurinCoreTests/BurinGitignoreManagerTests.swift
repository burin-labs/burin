import XCTest
import AcceptanceSupport
@testable import BurinCore

final class BurinGitignoreManagerTests: XCTestCase {
    private var tempDir: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = NSTemporaryDirectory() + "burin-gitignore-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tempDir)
        super.tearDown()
    }

    func testAppendPatternsCreatesNestedBurinGitignoreWhenRepoTracksBurin() throws {
        runGit(["init", "-q"], in: tempDir)

        try BurinGitignoreManager.appendPatterns(projectRoot: tempDir)

        let gitignorePath = (tempDir as NSString).appendingPathComponent(".burin/.gitignore")
        let content = try String(contentsOfFile: gitignorePath, encoding: .utf8)

        XCTAssertEqual(
            BurinGitignoreManager.configuration(projectRoot: tempDir),
            .nestedBurinGitignore
        )
        let desired = try XCTUnwrap(BurinGitignoreManager.burinGitignoreContents)
        XCTAssertEqual(
            content.trimmingCharacters(in: .whitespacesAndNewlines),
            desired.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        XCTAssertTrue(content.hasPrefix(BurinArtifactCatalog.markerHeader))
        XCTAssertTrue(content.contains("\n*\n"), "must deny by default")
        XCTAssertTrue(content.contains("!lessons.md"))
        XCTAssertTrue(content.contains("!hooks.json"))
        XCTAssertTrue(content.contains("!skills/**"))
    }

    /// The invariant is a git outcome, not a string: agent state must be
    /// ignored and shared project context must stay trackable, in a repo that
    /// never added a `.burin/` rule of its own.
    func testGeneratedMarkerIgnoresAgentStateButKeepsSharedContextTrackable() throws {
        runGit(["init", "-q"], in: tempDir)
        try BurinGitignoreManager.ensureProjectBurinDirectory(projectRoot: tempDir)

        for relativePath in [
            ".gitignore",
            "conversations/session.ndjson",
            "agents/agent-a.presence.json",
            "cache/llm.sqlite",
            "receipts/harnpack-demo.json",
            "worktrees/pr-monitor/pr-1/src/main.swift",
            "personas/state/run.json",
            "personas/oncall_captain/events.ndjson"
        ] {
            XCTAssertTrue(
                gitIgnores(relativePath),
                "\(relativePath) must stay out of git status"
            )
        }

        for relativePath in [
            "mcp.json",
            "lessons.md",
            "settings.json",
            "rules.md",
            "skills/ship/SKILL.md",
            "commands/deploy.md",
            "personas/oncall_captain.toml"
        ] {
            XCTAssertFalse(
                gitIgnores(relativePath),
                "\(relativePath) is shared context a team commits"
            )
        }
    }

    /// The generated marker denies everything under `.burin/`, so a naive
    /// `git check-ignore .burin/<anything>` probe would match our OWN file and
    /// report that every repository already ignores `.burin/`. The probe has to
    /// stay immune to the marker it is probing past.
    func testRepositoryDirectoryRulesAreRecognizedBeforeBurinExists() throws {
        runGit(["init", "-q"], in: tempDir)
        let directory = (tempDir as NSString).appendingPathComponent(".burin")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory))
        for pattern in [".burin", ".burin/", "**/.burin/"] {
            try "\(pattern)\n".write(
                toFile: (tempDir as NSString).appendingPathComponent(".gitignore"),
                atomically: true, encoding: .utf8
            )
            XCTAssertEqual(
                BurinGitignoreManager.configuration(projectRoot: tempDir), .projectIgnoresBurin,
                "directory-only rule \(pattern) must be recognized before creating the directory"
            )
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory))
        }
    }

    func testConfigurationStillReportsNestedAfterTheMarkerIsWritten() throws {
        runGit(["init", "-q"], in: tempDir)

        XCTAssertEqual(
            BurinGitignoreManager.configuration(projectRoot: tempDir),
            .nestedBurinGitignore
        )
        try BurinGitignoreManager.ensureProjectBurinDirectory(projectRoot: tempDir)
        XCTAssertEqual(
            BurinGitignoreManager.configuration(projectRoot: tempDir),
            .nestedBurinGitignore,
            "the marker must not make the repo look like it already ignores .burin/"
        )

        runGit(["add", "-f", ".burin/.gitignore"], in: tempDir)
        XCTAssertEqual(
            BurinGitignoreManager.configuration(projectRoot: tempDir),
            .nestedBurinGitignore,
            "tracking the marker must not change the configuration"
        )
        for pattern in [".burin", ".burin/", "**/.burin/"] {
            try "\(pattern)\n".write(
                toFile: (tempDir as NSString).appendingPathComponent(".gitignore"),
                atomically: true,
                encoding: .utf8
            )
            XCTAssertEqual(
                BurinGitignoreManager.configuration(projectRoot: tempDir),
                .projectIgnoresBurin,
                "repository-level \(pattern) must still be detected"
            )
        }
    }

    func testEnsureDoesNotClobberAHandWrittenIgnoreFile() throws {
        let burinDir = try BurinGitignoreManager.ensureProjectBurinDirectory(projectRoot: tempDir)
        let gitignorePath = (burinDir as NSString).appendingPathComponent(".gitignore")
        let handWritten = "# mine\nconversations/\n"
        try handWritten.write(toFile: gitignorePath, atomically: true, encoding: .utf8)

        try BurinGitignoreManager.ensureProjectBurinDirectory(projectRoot: tempDir)

        XCTAssertEqual(try String(contentsOfFile: gitignorePath, encoding: .utf8), handWritten)
    }

    func testNegatedRepositoryRuleDoesNotExcludeBurin() throws {
        runGit(["init", "-q"], in: tempDir)
        let rootIgnore = (tempDir as NSString).appendingPathComponent(".gitignore")
        try ".burin/\n!.burin/\n".write(toFile: rootIgnore, atomically: true, encoding: .utf8)
        XCTAssertEqual(BurinGitignoreManager.configuration(projectRoot: tempDir), .nestedBurinGitignore)
        try BurinGitignoreManager.ensureProjectBurinDirectory(projectRoot: tempDir)
        XCTAssertEqual(BurinGitignoreManager.configuration(projectRoot: tempDir), .nestedBurinGitignore)
    }

    func testConfiguredPersonalExclusionAlreadyCoversBurinDirectory() throws {
        runGit(["init", "-q"], in: tempDir)
        let personalExcludes = (tempDir as NSString).appendingPathComponent("personal-excludes")
        try ".burin/\n".write(toFile: personalExcludes, atomically: true, encoding: .utf8)
        runGit(["config", "core.excludesFile", personalExcludes], in: tempDir)

        XCTAssertEqual(BurinGitignoreManager.configuration(projectRoot: tempDir), .projectIgnoresBurin)
        XCTAssertTrue(BurinGitignoreManager.hasExistingPatterns(projectRoot: tempDir))
        try BurinGitignoreManager.appendPatterns(projectRoot: tempDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: BurinGitignoreManager.projectBurinDirectory(projectRoot: tempDir)))
    }

    func testRepositoryLocalExclusionAlreadyCoversBurinDirectory() throws {
        runGit(["init", "-q"], in: tempDir)
        try ".burin/\n".write(
            toFile: (tempDir as NSString).appendingPathComponent(".git/info/exclude"),
            atomically: true, encoding: .utf8
        )
        XCTAssertEqual(BurinGitignoreManager.configuration(projectRoot: tempDir), .projectIgnoresBurin)
        XCTAssertTrue(BurinGitignoreManager.hasExistingPatterns(projectRoot: tempDir))
    }

    func testEnsureSubdirectoryMarksTheOwningBurinDirectory() throws {
        let created = try BurinGitignoreManager.ensureProjectBurinSubdirectory(
            projectRoot: tempDir,
            relativePath: "conversations"
        )

        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: created, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: (tempDir as NSString).appendingPathComponent(".burin/.gitignore")
            )
        )
    }

    /// `git check-ignore` exits 0 when the path is ignored.
    private func gitIgnores(_ burinRelativePath: String) -> Bool {
        let path = ".burin/\(burinRelativePath)"
        do {
            let result = try TestProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/git"),
                arguments: ["check-ignore", "-q", path],
                currentDirectoryURL: URL(fileURLWithPath: tempDir),
                timeout: 10
            )
            return result.exitCode == 0
        } catch {
            XCTFail("git check-ignore \(path) failed to launch: \(error)")
            return false
        }
    }

    func testAppendPatternsNoOpsWhenRepoAlreadyIgnoresBurin() throws {
        runGit(["init", "-q"], in: tempDir)
        try ".burin/\n".write(
            toFile: (tempDir as NSString).appendingPathComponent(".gitignore"),
            atomically: true,
            encoding: .utf8
        )

        try BurinGitignoreManager.appendPatterns(projectRoot: tempDir)

        let nestedGitignore = (tempDir as NSString).appendingPathComponent(".burin/.gitignore")
        XCTAssertEqual(
            BurinGitignoreManager.configuration(projectRoot: tempDir),
            .projectIgnoresBurin
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: nestedGitignore))
    }

    // MARK: - Owner-only project state (#5747)

    /// `.burin/` holds conversation transcripts, feedback, prompt history and
    /// usage — every tool call and tool output of a session. Created with the
    /// default umask it lands at `0755`, readable by any other local account.
    /// Directory mode is the load-bearing control, so it is asserted on the
    /// real creation path rather than on a helper.
    #if !os(Windows)
    func testEnsureProjectBurinDirectoryIsOwnerOnly() throws {
        let burinDir = try BurinGitignoreManager.ensureProjectBurinDirectory(projectRoot: tempDir)
        XCTAssertEqual(try posixMode(of: burinDir), 0o700)
    }

    func testEnsureProjectBurinSubdirectoryRestrictsEveryLevel() throws {
        let leaf = try BurinGitignoreManager.ensureProjectBurinSubdirectory(
            projectRoot: tempDir,
            relativePath: "personas/state"
        )
        XCTAssertEqual(try posixMode(of: leaf), 0o700)
        XCTAssertEqual(
            try posixMode(of: (tempDir as NSString).appendingPathComponent(".burin/personas")),
            0o700
        )
        XCTAssertEqual(
            try posixMode(of: BurinGitignoreManager.projectBurinDirectory(projectRoot: tempDir)),
            0o700
        )
    }

    /// A project created by an earlier build is repaired on the next open
    /// rather than staying exposed for the life of the project.
    func testExistingWorldReadableBurinDirectoryIsRepaired() throws {
        let burinDir = BurinGitignoreManager.projectBurinDirectory(projectRoot: tempDir)
        try FileManager.default.createDirectory(atPath: burinDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: burinDir
        )
        XCTAssertEqual(try posixMode(of: burinDir), 0o755, "precondition: exposed")

        try BurinGitignoreManager.ensureProjectBurinDirectory(projectRoot: tempDir)

        XCTAssertEqual(try posixMode(of: burinDir), 0o700)
    }

    private func posixMode(of path: String) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        let permissions = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber)
        return permissions.intValue & 0o777
    }
    #endif

    private func runGit(_ arguments: [String], in directory: String) {
        do {
            let result = try TestProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/git"),
                arguments: arguments,
                currentDirectoryURL: URL(fileURLWithPath: directory),
                timeout: 10
            )
            guard result.exitCode == 0 else {
                XCTFail("git \(arguments.joined(separator: " ")) failed: \(result.stderr)")
                return
            }
        } catch {
            XCTFail("git \(arguments.joined(separator: " ")) failed to launch: \(error)")
            return
        }
    }
}
