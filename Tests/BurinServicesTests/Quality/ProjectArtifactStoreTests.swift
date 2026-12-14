import XCTest
@testable import BurinServices
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

final class ProjectArtifactStoreTests: XCTestCase {
    private var boundary: URL!

    override func setUpWithError() throws {
        boundary = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-artifact-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: boundary, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let boundary, boundary.lastPathComponent.hasPrefix("burin-artifact-store-") {
            try? FileManager.default.removeItem(at: boundary)
        }
        boundary = nil
    }

    func testProjectArtifactStoreResolvesGitRoot() throws {
        let project = boundary.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let file = project.appendingPathComponent("nested/deep/file.swift").path
        let resolved = ProjectArtifactStore.resolveProjectRoot(forFile: file, boundaryDirectory: boundary)
        XCTAssertEqual(resolved, project.path)
        XCTAssertEqual(ProjectArtifactStore.relativePath(file, projectRoot: project.path), "nested/deep/file.swift")
    }

    // A `.burin` sitting AT the temp boundary is scratch (IPC staging can leave
    // one there, #4378/#4379). The walk must stop at the boundary and return nil
    // rather than latch onto it and write product artifacts into shared scratch.
    func testResolveStopsAtBoundaryAndIgnoresBoundaryMarker() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: boundary.appendingPathComponent(".burin"), withIntermediateDirectories: true)
        let nested = boundary.appendingPathComponent("proj", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        let file = nested.appendingPathComponent("main.swift")

        let root = ProjectArtifactStore.resolveProjectRoot(forFile: file.path, boundaryDirectory: boundary)
        XCTAssertNil(root, "a `.burin` AT the temp boundary must not be treated as a project root")
    }

    // A `.burin` marker strictly BELOW the boundary is a real project and must
    // still resolve — the boundary only rejects the scratch root itself.
    func testResolveHonorsMarkerStrictlyBelowBoundary() throws {
        let fm = FileManager.default
        let projectRoot = boundary.appendingPathComponent("proj", isDirectory: true)
        try fm.createDirectory(at: projectRoot.appendingPathComponent(".burin"), withIntermediateDirectories: true)
        let file = projectRoot.appendingPathComponent("src/main.swift")
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)

        let root = ProjectArtifactStore.resolveProjectRoot(forFile: file.path, boundaryDirectory: boundary)
        XCTAssertNotNil(root, "a `.burin` below the boundary is a real project root")
        XCTAssertEqual(
            root.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
            projectRoot.resolvingSymlinksInPath().path
        )
    }

    // A marker on a world-writable + sticky (`1777`) directory is shared scratch
    // (the mode of /tmp, /private/tmp, /var/tmp, /dev/shm) and must be rejected
    // even when it sits below the boundary — the semantic guard that catches a
    // literal /tmp path while $TMPDIR points elsewhere.
    func testResolveRejectsMarkerOnStickyWorldWritableDirectory() throws {
        let fm = FileManager.default
        let scratch = boundary.appendingPathComponent("scratch", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        try fm.createDirectory(at: scratch.appendingPathComponent(".burin"), withIntermediateDirectories: true)
        // Set sticky + world-writable via chmod(2) so the bit is applied verbatim.
        XCTAssertEqual(chmod(scratch.path, 0o1777), 0, "test setup: chmod 1777 must succeed")
        let file = scratch.appendingPathComponent("main.swift")

        let root = ProjectArtifactStore.resolveProjectRoot(forFile: file.path, boundaryDirectory: boundary)
        XCTAssertNil(root, "a `.burin` on a sticky world-writable scratch dir must not resolve to a project root")
    }

    // No marker below the boundary → nil (never walks past the boundary).
    func testResolveReturnsNilWithoutMarkerBelowBoundary() throws {
        let fm = FileManager.default
        let nested = boundary.appendingPathComponent("proj", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        let file = nested.appendingPathComponent("main.swift")

        let root = ProjectArtifactStore.resolveProjectRoot(forFile: file.path, boundaryDirectory: boundary)
        XCTAssertNil(root, "no `.burin`/`.git` below the boundary must resolve to nil")
    }
}
