import Foundation
import XCTest
@testable import BurinCore

final class ToolchainWorkspaceReadRootTests: XCTestCase {
    func testWorkspaceToolchainDoesNotBecomeReadOnlyButSiblingDoes() throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let project = fixture.appendingPathComponent("project")
        let cargo = project.appendingPathComponent(".burin/headless-cache/cargo-home")
        let sibling = fixture.appendingPathComponent("project-cargo")
        try FileManager.default.createDirectory(at: cargo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let cargoPath = try XCTUnwrap(ToolchainReadRoot.canonicalPath(cargo.path))
        let siblingPath = try XCTUnwrap(ToolchainReadRoot.canonicalPath(sibling.path))

        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let casesURL = repo.appendingPathComponent("spec/toolchain-workspace-scope-fixtures.json")
        let cases = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: casesURL)) as? [[String: Any]])
        for row in cases {
            let relative = try XCTUnwrap(row["candidate"] as? String)
            let candidate = project.appendingPathComponent(relative).path
            let canonical = try XCTUnwrap(ToolchainReadRoot.canonicalPath(candidate))
            let roots = ToolchainReadRoot.resolved(
                environment: ["HOME": fixture.path, "CARGO_HOME": candidate], workspaceRoot: project.path
            )
            XCTAssertEqual(roots.contains(canonical), try XCTUnwrap(row["readOnly"] as? Bool), relative)
        }

        let inside = ToolchainReadRoot.resolved(
            environment: ["HOME": fixture.path, "CARGO_HOME": cargo.path], workspaceRoot: project.path
        )
        XCTAssertFalse(inside.contains(cargoPath))
        let outside = ToolchainReadRoot.resolved(
            environment: ["HOME": fixture.path, "CARGO_HOME": sibling.path], workspaceRoot: project.path
        )
        XCTAssertTrue(outside.contains(siblingPath))
        let noWorkspace = ToolchainReadRoot.resolved(environment: ["HOME": fixture.path, "CARGO_HOME": cargo.path])
        XCTAssertTrue(noWorkspace.contains(cargoPath))
    }
}
