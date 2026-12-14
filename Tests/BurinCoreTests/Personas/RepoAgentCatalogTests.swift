//
//  RepoAgentCatalogTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

final class RepoAgentCatalogTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RepoAgentCatalogTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testLoadsRootAndNestedBurinAgentsWithScopes() throws {
        try writeAgent(
            at: root.appendingPathComponent(".burin/agents/reviewer.md"),
            name: "Reviewer",
            description: "Review code.",
            body: "Review carefully."
        )
        let packageRoot = root.appendingPathComponent("packages/auth")
        try writeAgent(
            at: packageRoot.appendingPathComponent(".burin/agents/auth.md"),
            name: "Auth Agent",
            description: "Work on auth.",
            body: "Use auth conventions."
        )

        let snapshot = RepoAgentCatalog().load(projectRoot: root.path, workspaceTrust: .trusted)

        XCTAssertEqual(snapshot.validationIssues, [])
        XCTAssertEqual(Set(snapshot.definitions.map(\.name)), ["Reviewer", "Auth Agent"])
        let auth = try XCTUnwrap(snapshot.definitions.first { $0.name == "Auth Agent" })
        XCTAssertEqual(auth.scopeRoot, packageRoot.path)
        XCTAssertTrue(auth.isScoped(to: packageRoot.appendingPathComponent("src/login.ts").path, projectRoot: root.path))
        XCTAssertFalse(auth.isScoped(to: root.appendingPathComponent("README.md").path, projectRoot: root.path))
        XCTAssertFalse(auth.isScoped(to: nil, projectRoot: root.path))

        let reviewer = try XCTUnwrap(snapshot.definitions.first { $0.name == "Reviewer" })
        XCTAssertEqual(reviewer.id, "repo-agent-reviewer")
        XCTAssertTrue(reviewer.isScoped(to: nil, projectRoot: root.path))
        XCTAssertEqual(auth.id, "repo-agent-packages-auth-auth")
    }

    func testInvalidFrontmatterSurfacesValidationIssue() throws {
        let invalid = root.appendingPathComponent(".burin/agents/broken.md")
        try FileManager.default.createDirectory(at: invalid.deletingLastPathComponent(), withIntermediateDirectories: true)
        try """
        ---
        description: Missing name.
        ---

        Body.
        """.write(to: invalid, atomically: true, encoding: .utf8)

        let snapshot = RepoAgentCatalog().load(projectRoot: root.path, workspaceTrust: .trusted)

        XCTAssertTrue(snapshot.definitions.isEmpty)
        XCTAssertEqual(snapshot.validationIssues.count, 1)
        XCTAssertEqual(
            URL(fileURLWithPath: snapshot.validationIssues.first?.path ?? "").standardizedFileURL.path,
            invalid.standardizedFileURL.path
        )
        XCTAssertTrue(snapshot.validationIssues.first?.message.contains("name") == true)
    }

    func testInvalidEnumFrontmatterSurfacesValidationIssue() throws {
        let invalid = root.appendingPathComponent(".burin/agents/broken-tier.md")
        try FileManager.default.createDirectory(at: invalid.deletingLastPathComponent(), withIntermediateDirectories: true)
        try """
        ---
        name: Broken
        description: Invalid tier.
        tier: root
        ---

        Body.
        """.write(to: invalid, atomically: true, encoding: .utf8)

        let snapshot = RepoAgentCatalog().load(projectRoot: root.path, workspaceTrust: .trusted)

        XCTAssertTrue(snapshot.definitions.isEmpty)
        XCTAssertEqual(snapshot.validationIssues.count, 1)
        XCTAssertTrue(snapshot.validationIssues.first?.message.contains("tier") == true)
    }

    func testUntrustedWorkspaceSkipsRepoAgents() throws {
        try writeAgent(
            at: root.appendingPathComponent(".burin/agents/reviewer.md"),
            name: "Reviewer",
            description: "Review code.",
            body: "Review carefully."
        )

        let snapshot = RepoAgentCatalog().load(projectRoot: root.path, workspaceTrust: .untrusted)

        XCTAssertTrue(snapshot.definitions.isEmpty)
        XCTAssertTrue(snapshot.validationIssues.isEmpty)
    }

    func testImportCompatibleAgentsCopiesIntoBurinAgents() throws {
        let claudeAgent = root.appendingPathComponent(".claude/agents/release.md")
        let packageRoot = root.appendingPathComponent("packages/auth")
        let githubAgent = packageRoot.appendingPathComponent(".github/agents/auth-review.md")
        try writeAgent(
            at: claudeAgent,
            name: "Release Agent",
            description: "Prepare releases.",
            body: "Cut release notes."
        )
        try writeAgent(
            at: githubAgent,
            name: "Auth Review Agent",
            description: "Review auth changes.",
            body: "Stay inside the auth package."
        )

        let result = RepoAgentCatalog().importCompatibleAgents(projectRoot: root.path)

        XCTAssertEqual(result.issues, [])
        XCTAssertEqual(result.writtenPaths.count, 2)
        let imported = root.appendingPathComponent(".burin/agents/release.md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: imported.path))
        let text = try String(contentsOf: imported, encoding: .utf8)
        XCTAssertTrue(text.contains("name: \"Release Agent\""))
        XCTAssertTrue(text.contains("Cut release notes."))

        let nestedImported = packageRoot.appendingPathComponent(".burin/agents/auth-review.md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: nestedImported.path))
        let nestedText = try String(contentsOf: nestedImported, encoding: .utf8)
        XCTAssertTrue(nestedText.contains("name: \"Auth Review Agent\""))
        XCTAssertTrue(nestedText.contains("Stay inside the auth package."))
    }

    private func writeAgent(
        at url: URL,
        name: String,
        description: String,
        body: String
    ) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try """
        ---
        name: \(name)
        description: \(description)
        model: claude-haiku-4-5-20251001
        tools: [git, npm]
        tier: edit
        memory: project
        isolation: workspace
        maxTurns: 12
        ---

        \(body)
        """.write(to: url, atomically: true, encoding: .utf8)
    }
}
