import Foundation
import XCTest
@testable import BurinApp

final class WorkspaceRepositoryMetadataTests: XCTestCase {
    func testPhysicalAncestorsAndGitEnvironmentAreDistinguished() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let repository = root.appendingPathComponent("repository", isDirectory: true)
        let workspace = repository.appendingPathComponent("workspace", isDirectory: true)
        let link = root.appendingPathComponent("linked-workspace", isDirectory: true)
        try files.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        XCTAssertEqual(WorkspaceRepositoryMetadata.presence(root: workspace.path, environment: [:]), .absent)
        XCTAssertEqual(
            WorkspaceRepositoryMetadata.presence(root: workspace.path, environment: ["GIT_DIR": "other"]),
            .unknown
        )
        XCTAssertEqual(
            WorkspaceRepositoryMetadata.presence(root: root.appendingPathComponent("missing").path, environment: [:]),
            .unknown
        )

        try "gitdir: elsewhere".write(to: repository.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        try files.createSymbolicLink(at: link, withDestinationURL: workspace)
        XCTAssertEqual(WorkspaceRepositoryMetadata.presence(root: workspace.path, environment: [:]), .present)
        XCTAssertEqual(WorkspaceRepositoryMetadata.presence(root: link.path, environment: [:]), .present)
        // A subfolder of the repository, reached directly or through a link,
        // starts above; the repository's own folder does not.
        XCTAssertTrue(WorkspaceRepositoryMetadata.observe(root: workspace.path, environment: [:]).startsAbove)
        XCTAssertTrue(WorkspaceRepositoryMetadata.observe(root: link.path, environment: [:]).startsAbove)
        XCTAssertFalse(WorkspaceRepositoryMetadata.observe(root: repository.path, environment: [:]).startsAbove)
    }

    func testOnlyAResolvedAppleStubWithMissingToolsIsUnavailable() {
        let path = ["PATH": "/usr/bin"]
        XCTAssertTrue(WorkspaceRepositoryMetadata.systemGitStubUnavailable(environment: path) { false })
        XCTAssertFalse(WorkspaceRepositoryMetadata.systemGitStubUnavailable(environment: path) { true })
        XCTAssertFalse(WorkspaceRepositoryMetadata.systemGitStubUnavailable(environment: path) { nil })
        XCTAssertFalse(WorkspaceRepositoryMetadata.systemGitStubUnavailable(environment: ["PATH": ":/usr/bin"]) { false })
    }

    func testGitResolverSkipsAppleStubButFindsIndependentGit() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let alias = root.appendingPathComponent("alias", isDirectory: true)
        let independent = root.appendingPathComponent("independent", isDirectory: true)
        try files.createDirectory(at: alias, withIntermediateDirectories: true)
        try files.createDirectory(at: independent, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try files.createSymbolicLink(atPath: alias.appendingPathComponent("git").path, withDestinationPath: "/usr/bin/git")
        let binary = independent.appendingPathComponent("git")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: binary)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)

        XCTAssertNil(WorkspaceGit.executable(searchDirectories: [alias.path]) { false })
        XCTAssertEqual(WorkspaceGit.executable(searchDirectories: [alias.path]) { true }?.path, alias.appendingPathComponent("git").path)
        XCTAssertEqual(
            WorkspaceGit.executable(searchDirectories: [alias.path, independent.path]) { false }?.path,
            binary.path
        )
        XCTAssertEqual(WorkspaceGit.executable(searchDirectories: [independent.path]) {
            XCTFail("An independent Git must not require Apple developer tools")
            return false
        }?.path, binary.path)
    }
}
