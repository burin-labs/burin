//
//  WorktreeSyncManifestTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

final class WorktreeSyncManifestTests: XCTestCase {
    private var root: String!

    override func setUp() {
        super.setUp()
        root = NSTemporaryDirectory() + "burin-worktreesync-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        // Manifest tests consume a profile; environment-pipeline integration
        // has its own suite and must not become an implicit wall-clock fixture.
        try? RepoEnvironmentProfile().save(projectRoot: root)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: root)
        super.tearDown()
    }

    func testDefaultManifestIncludesDurableStateAndDisablesLockfileInstalls() throws {
        try #"{"scripts":{"test":"vitest"}}"#.write(
            toFile: root + "/package.json",
            atomically: true,
            encoding: .utf8
        )
        try "{}".write(toFile: root + "/package-lock.json", atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: root + "/node_modules", withIntermediateDirectories: true)
        try RepoEnvironmentProfile(
            artifactPolicies: [
                RepoArtifactPolicy(
                    path: "node_modules",
                    strategy: .linkOrInstallFromLockfile,
                    reason: "Node dependencies are recreated from the lockfile."
                )
            ]
        ).save(projectRoot: root)

        let manifest = WorktreeSyncManifestStore.defaultManifest(projectRoot: root)

        XCTAssertTrue(manifest.paths.contains {
            $0.path == ".burin/settings.json" && $0.enabled && $0.strategy == .copy
        })
        let nodeModules = try XCTUnwrap(manifest.paths.first { $0.path == "node_modules" })
        XCTAssertFalse(nodeModules.enabled)
        XCTAssertEqual(nodeModules.strategy, .installFromLockfile)
        XCTAssertEqual(nodeModules.macos, .clone)
        XCTAssertEqual(nodeModules.linux, .rsync)
    }

    func testManifestRoundTripsToml() throws {
        let expected = WorktreeSyncManifest(paths: [
            WorktreeSyncPath(
                path: ".cache/tool",
                label: "tool cache",
                enabled: false,
                strategy: .skip,
                macos: .clone,
                linux: .rsync,
                windows: .rsync,
                deleteExtraneous: true,
                reason: "test fixture"
            )
        ])

        try WorktreeSyncManifestStore.write(expected, projectRoot: root)

        let loaded = try WorktreeSyncManifestStore.load(projectRoot: root)
        XCTAssertEqual(loaded, expected)
        let text = try String(
            contentsOfFile: WorktreeSyncManifestStore.path(projectRoot: root),
            encoding: .utf8
        )
        XCTAssertTrue(text.contains(#"macos = "clone""#))
        XCTAssertTrue(text.contains(#"delete_extraneous = true"#))
    }

    func testSafeRelativePathValidation() {
        XCTAssertTrue(WorktreeSyncManifestStore.isSafeRelativePath(".burin/settings.json"))
        XCTAssertTrue(WorktreeSyncManifestStore.isSafeRelativePath("node_modules"))
        XCTAssertFalse(WorktreeSyncManifestStore.isSafeRelativePath(""))
        XCTAssertFalse(WorktreeSyncManifestStore.isSafeRelativePath("/tmp/cache"))
        XCTAssertFalse(WorktreeSyncManifestStore.isSafeRelativePath("../outside"))
        XCTAssertFalse(WorktreeSyncManifestStore.isSafeRelativePath("cache/../outside"))
    }

    func testPartialTomlPathGetsSafeDefaults() throws {
        try """
        [[paths]]
        path = ".burin/settings.json"
        """.write(toFile: WorktreeSyncManifestStore.path(projectRoot: root), atomically: true, encoding: .utf8)

        let manifest = try WorktreeSyncManifestStore.load(projectRoot: root)

        XCTAssertTrue(manifest.enabled)
        XCTAssertEqual(manifest.paths.first?.enabled, true)
        XCTAssertEqual(manifest.paths.first?.strategy, .copy)
        XCTAssertEqual(manifest.paths.first?.deleteExtraneous, false)
    }

    func testDoctorUsesDefaultManifestWhenMissing() throws {
        try FileManager.default.createDirectory(atPath: root + "/.burin", withIntermediateDirectories: true)
        try "{}".write(toFile: root + "/.burin/settings.json", atomically: true, encoding: .utf8)

        let inspection = WorktreeSyncManifestDoctor.inspect(projectRoot: root)

        XCTAssertFalse(inspection.report.manifestExists)
        XCTAssertEqual(inspection.report.source, WorktreeSyncManifestDoctor.defaultManifestSource)
        XCTAssertTrue(inspection.report.valid)
        XCTAssertFalse(inspection.usingDefaultFallback)
        XCTAssertTrue(inspection.manifest.paths.contains { $0.path == ".burin/settings.json" })
        XCTAssertGreaterThan(inspection.report.totalPaths, 0)
    }

    func testDoctorReportsValidSavedManifest() throws {
        let manifest = WorktreeSyncManifest(paths: [
            WorktreeSyncPath(path: ".burin/settings.json", label: "settings")
        ])
        try WorktreeSyncManifestStore.write(manifest, projectRoot: root)

        let inspection = WorktreeSyncManifestDoctor.inspect(projectRoot: root)

        XCTAssertTrue(inspection.report.manifestExists)
        XCTAssertEqual(inspection.report.source, WorktreeSyncManifestDoctor.savedManifestSource)
        XCTAssertTrue(inspection.report.valid)
        XCTAssertEqual(inspection.report.totalPaths, 1)
        XCTAssertEqual(inspection.report.enabledPaths, 1)
        XCTAssertFalse(inspection.usingDefaultFallback)
    }

    func testDoctorFallsBackWhenSavedManifestIsInvalidToml() throws {
        try "schema_version = ".write(
            toFile: WorktreeSyncManifestStore.path(projectRoot: root),
            atomically: true,
            encoding: .utf8
        )

        let inspection = WorktreeSyncManifestDoctor.inspect(projectRoot: root)

        XCTAssertTrue(inspection.report.manifestExists)
        XCTAssertFalse(inspection.report.valid)
        XCTAssertTrue(inspection.usingDefaultFallback)
        XCTAssertTrue(inspection.report.issues.contains { $0.contains("failed to load") })
        XCTAssertGreaterThan(inspection.manifest.paths.count, 0)
    }

    func testDoctorValidatesUnsafeAndDuplicatePaths() {
        let manifest = WorktreeSyncManifest(
            schemaVersion: 99,
            paths: [
                WorktreeSyncPath(path: "../outside"),
                WorktreeSyncPath(path: "../outside", label: "", reason: "")
            ]
        )

        let report = WorktreeSyncManifestDoctor.report(
            manifest: manifest,
            projectRoot: root,
            source: WorktreeSyncManifestDoctor.defaultManifestSource,
            manifestExists: false
        )

        XCTAssertFalse(report.valid)
        XCTAssertTrue(report.issues.contains("schema_version must be 1, got 99."))
        XCTAssertTrue(report.issues.contains("paths[0].path must be a safe relative path."))
        XCTAssertTrue(report.issues.contains("paths[1].path duplicates another sync path."))
        XCTAssertTrue(report.issues.contains("paths[1].label must not be empty when present."))
        XCTAssertTrue(report.issues.contains("paths[1].reason must not be empty when present."))
    }
}
