//
//  AgentOutputStyleStoreTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

final class AgentOutputStyleStoreTests: XCTestCase {
    func testSaveAndActivateProjectOutputStyle() throws {
        let fixture = try makeFixture()
        let store = AgentOutputStyleStore(homeDirectory: fixture.home)

        let style = try store.saveStyle(
            id: "direct",
            scope: .project,
            name: "Direct",
            body: "# Direct\n\nAnswer with concise engineering prose.",
            workspaceRoot: fixture.workspace.path
        )
        try store.setActiveStyle(id: style.id, scope: style.scope, workspaceRoot: fixture.workspace.path)

        XCTAssertNil(try store.activeStyle(workspaceRoot: fixture.workspace.path))
        XCTAssertEqual(try store.listStyles(workspaceRoot: fixture.workspace.path), [])
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: fixture.workspace.path)
        let active = try XCTUnwrap(store.activeStyle(workspaceRoot: fixture.workspace.path))
        let block = try store.renderActiveStyleBlock(workspaceRoot: fixture.workspace.path)

        XCTAssertEqual(active.id, "direct")
        XCTAssertTrue(block.contains("<output_style name=\"Direct\" scope=\"project\""))
        XCTAssertTrue(block.contains("Answer with concise engineering prose."))
    }

    func testCycleActiveStyleWraps() throws {
        let fixture = try makeFixture()
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: fixture.workspace.path)
        let store = AgentOutputStyleStore(homeDirectory: fixture.home)

        _ = try store.saveStyle(id: "a", scope: .project, name: "A", body: "# A", workspaceRoot: fixture.workspace.path)
        _ = try store.saveStyle(id: "b", scope: .project, name: "B", body: "# B", workspaceRoot: fixture.workspace.path)
        try store.setActiveStyle(id: "a", scope: .project, workspaceRoot: fixture.workspace.path)

        XCTAssertEqual(try store.cycleActiveStyle(workspaceRoot: fixture.workspace.path)?.id, "b")
        XCTAssertEqual(try store.cycleActiveStyle(workspaceRoot: fixture.workspace.path)?.id, "a")
    }

    func testCycleActiveStyleStartsAtFirstStyleWhenNoSelectionExists() throws {
        let fixture = try makeFixture()
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: fixture.workspace.path)
        let store = AgentOutputStyleStore(homeDirectory: fixture.home)

        _ = try store.saveStyle(id: "a", scope: .project, name: "A", body: "# A", workspaceRoot: fixture.workspace.path)
        _ = try store.saveStyle(id: "b", scope: .project, name: "B", body: "# B", workspaceRoot: fixture.workspace.path)

        XCTAssertEqual(try store.cycleActiveStyle(workspaceRoot: fixture.workspace.path)?.id, "a")
    }

    func testProjectStylesSortBeforeUserStyles() throws {
        let fixture = try makeFixture()
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: fixture.workspace.path)
        let store = AgentOutputStyleStore(homeDirectory: fixture.home)
        _ = try store.saveStyle(id: "user-style", scope: .user, name: "User", body: "# User", workspaceRoot: fixture.workspace.path)
        _ = try store.saveStyle(id: "project-style", scope: .project, name: "Project", body: "# Project", workspaceRoot: fixture.workspace.path)

        let styles = try store.listStyles(workspaceRoot: fixture.workspace.path)

        XCTAssertEqual(styles.map(\.scope), [.project, .user])
    }

    func testRenderActiveStyleEscapesTagAttributes() throws {
        let fixture = try makeFixture()
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: fixture.workspace.path)
        let store = AgentOutputStyleStore(homeDirectory: fixture.home)
        let style = try store.saveStyle(
            id: "review",
            scope: .project,
            name: "Review \"Fast\" <Strict>",
            body: "# Review \"Fast\" <Strict>\n\nBe direct.",
            workspaceRoot: fixture.workspace.path
        )
        try store.setActiveStyle(id: style.id, scope: style.scope, workspaceRoot: fixture.workspace.path)

        let block = try store.renderActiveStyleBlock(workspaceRoot: fixture.workspace.path)

        XCTAssertTrue(block.contains("name=\"Review &quot;Fast&quot; &lt;Strict&gt;\""))
    }

    private struct StyleFixture {
        let root: URL
        let home: URL
        let workspace: URL
    }

    private func makeFixture() throws -> StyleFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-output-style-store-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        let home = root.appendingPathComponent("home", isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return StyleFixture(root: root, home: home, workspace: workspace)
    }
}
