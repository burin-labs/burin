//
//  UserProfileStoreTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

final class UserProfileStoreTests: XCTestCase {
    func testAppendUsesPrototypeCompatibleFormatAndDeduplicates() throws {
        let fixture = try makeFixture()
        let store = UserProfileStore(homeDirectory: fixture.home)
        let date = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 4, day: 25, hour: 12)))

        let first = try store.appendBullet(
            scope: "project",
            bullet: "All services standardize 429 with body `{error: 'rate_limited'}`.",
            workspaceRoot: fixture.workspace.path,
            cwd: fixture.workspace.path,
            date: date
        )

        XCTAssertTrue(first.written)
        XCTAssertFalse(first.deduplicated)
        XCTAssertEqual(first.path, fixture.workspace.appendingPathComponent(".harn/USER_PROFILE.md").path)
        XCTAssertEqual(
            try String(contentsOfFile: first.path, encoding: .utf8),
            "\n\n## Auto-learned 2026-04-25\n- All services standardize 429 with body `{error: 'rate_limited'}`.\n"
        )

        let second = try store.appendBullet(
            scope: "project",
            bullet: "All services standardize 429 with body `{error: 'rate_limited'}`.",
            workspaceRoot: fixture.workspace.path,
            cwd: fixture.workspace.path,
            date: date
        )

        XCTAssertFalse(second.written)
        XCTAssertTrue(second.deduplicated)
        XCTAssertEqual(
            try String(contentsOfFile: first.path, encoding: .utf8),
            "\n\n## Auto-learned 2026-04-25\n- All services standardize 429 with body `{error: 'rate_limited'}`.\n"
        )
    }

    func testLoadLayersUsesMostSpecificLastOrder() throws {
        let fixture = try makeFixture()
        let packageDir = fixture.workspace.appendingPathComponent("packages/api", isDirectory: true)
        try FileManager.default.createDirectory(at: packageDir, withIntermediateDirectories: true)
        let store = UserProfileStore(homeDirectory: fixture.home)
        let date = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 4, day: 25, hour: 12)))

        _ = try store.appendBullet(scope: "user", bullet: "Prefer concise plans.", workspaceRoot: fixture.workspace.path, cwd: packageDir.path, date: date)
        _ = try store.appendBullet(scope: "project", bullet: "Use Express 4.", workspaceRoot: fixture.workspace.path, cwd: packageDir.path, date: date)
        _ = try store.appendBullet(scope: "cwd", bullet: "This package uses Mocha.", workspaceRoot: fixture.workspace.path, cwd: packageDir.path, date: date)

        let layers = try store.loadLayers(workspaceRoot: fixture.workspace.path, cwd: packageDir.path)

        XCTAssertEqual(layers.map(\.scope), [.user, .project, .cwd])
        XCTAssertEqual(layers.map { $0.bullets.map(\.text) }, [
            ["Prefer concise plans."],
            ["Use Express 4."],
            ["This package uses Mocha."]
        ])
    }

    func testCwdScopeMustStayUnderWorkspaceRoot() throws {
        let fixture = try makeFixture()
        let outside = fixture.root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let store = UserProfileStore(homeDirectory: fixture.home)

        XCTAssertThrowsError(
            try store.appendBullet(
                scope: "cwd",
                bullet: "Never write outside the workspace.",
                workspaceRoot: fixture.workspace.path,
                cwd: outside.path
            )
        ) { error in
            XCTAssertEqual(
                error as? UserProfileStoreError,
                .cwdOutsideWorkspace(cwd: outside.path, workspaceRoot: fixture.workspace.path)
            )
        }
    }

    func testForgetBulletDeletesFromDisk() throws {
        let fixture = try makeFixture()
        let store = UserProfileStore(homeDirectory: fixture.home)
        let date = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 4, day: 25, hour: 12)))

        let first = try store.appendBullet(
            scope: "project",
            bullet: "Use snake_case database columns.",
            workspaceRoot: fixture.workspace.path,
            cwd: fixture.workspace.path,
            date: date
        )
        _ = try store.appendBullet(
            scope: "project",
            bullet: "Use UUID primary keys.",
            workspaceRoot: fixture.workspace.path,
            cwd: fixture.workspace.path,
            date: date
        )

        try store.forgetBullet(
            scope: .project,
            bullet: "Use snake_case database columns.",
            workspaceRoot: fixture.workspace.path,
            cwd: fixture.workspace.path
        )

        let body = try String(contentsOfFile: first.path, encoding: .utf8)
        XCTAssertFalse(body.contains("Use snake_case database columns."))
        XCTAssertTrue(body.contains("- Use UUID primary keys."))
    }

    private struct ProfileFixture {
        let root: URL
        let home: URL
        let workspace: URL
    }

    private func makeFixture() throws -> ProfileFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-user-profile-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        let home = root.appendingPathComponent("home", isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return ProfileFixture(root: root, home: home, workspace: workspace)
    }
}
