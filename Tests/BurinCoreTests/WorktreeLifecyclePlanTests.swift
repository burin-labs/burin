//
//  WorktreeLifecyclePlanTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

final class WorktreeLifecyclePlanTests: XCTestCase {
    private var root: String!

    override func setUp() {
        super.setUp()
        root = NSTemporaryDirectory() + "burin-lifecycle-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: root)
        super.tearDown()
    }

    func testDefaultPlanImportsCodexEnvironmentSetupAndDisablesDuplicateProfileSetup() throws {
        try FileManager.default.createDirectory(
            atPath: root + "/.codex/environments",
            withIntermediateDirectories: true
        )
        try """
        version = 1
        name = "fixture"

        [setup]
        script = '''
        ./scripts/dev-setup.sh
        '''
        """.write(
            toFile: root + "/.codex/environments/environment.toml",
            atomically: true,
            encoding: .utf8
        )
        try #"{"scripts":{"test":"vitest"}}"#.write(
            toFile: root + "/package.json",
            atomically: true,
            encoding: .utf8
        )
        try "{}".write(toFile: root + "/package-lock.json", atomically: true, encoding: .utf8)
        try RepoEnvironmentProfile(
            setupCommands: [
                RepoEnvironmentCommand(
                    id: "node-setup-root",
                    label: "Install Node dependencies",
                    command: "npm ci",
                    reason: "package-lock.json"
                )
            ],
            artifactPolicies: [
                RepoArtifactPolicy(
                    path: "node_modules",
                    strategy: .linkOrInstallFromLockfile,
                    reason: "Node dependencies are recreated from the lockfile."
                )
            ]
        ).save(projectRoot: root)

        let plan = WorktreeLifecyclePlanStore.defaultPlan(projectRoot: root)

        XCTAssertEqual(plan.setupCommands.first?.id, "codex-environment-setup")
        XCTAssertEqual(plan.setupCommands.first?.command, "./scripts/dev-setup.sh")
        XCTAssertTrue(plan.setupCommands.first?.enabled == true)
        let profileSetup = try XCTUnwrap(plan.setupCommands.first { $0.id == "setup-node-setup-root" })
        XCTAssertFalse(profileSetup.enabled)
    }

    func testDefaultPlanCreatesEnabledTeardownForDisposableArtifactPolicies() throws {
        try #"{"scripts":{"test":"vitest"}}"#.write(
            toFile: root + "/package.json",
            atomically: true,
            encoding: .utf8
        )
        try "{}".write(toFile: root + "/package-lock.json", atomically: true, encoding: .utf8)
        try RepoEnvironmentProfile(
            artifactPolicies: [
                RepoArtifactPolicy(
                    path: "node_modules",
                    strategy: .linkOrInstallFromLockfile,
                    reason: "Node dependencies are recreated from the lockfile."
                )
            ]
        ).save(projectRoot: root)

        let plan = WorktreeLifecyclePlanStore.defaultPlan(projectRoot: root)

        let cleanup = try XCTUnwrap(plan.teardownCommands.first { $0.id == "cleanup-node-modules" })
        XCTAssertTrue(cleanup.enabled)
        XCTAssertEqual(cleanup.command, "rm -rf -- 'node_modules'")
    }

    func testPlanRoundTripsToml() throws {
        let expected = WorktreeLifecyclePlan(
            setupOnCreate: true,
            teardownOnRemove: false,
            setupCommands: [
                WorktreeLifecycleCommand(
                    id: "setup-one",
                    label: "Setup one",
                    command: """
                    set -e
                    FOO=bar ./setup.sh
                    """,
                    workingDirectory: "tools",
                    environment: ["CACHE_DIR": ".burin/cache"],
                    timeoutSeconds: 42,
                    reason: "fixture"
                )
            ],
            teardownCommands: [
                WorktreeLifecycleCommand(
                    id: "cleanup-cache",
                    label: "Clean cache",
                    enabled: false,
                    command: "rm -rf .cache",
                    timeoutSeconds: 10
                )
            ]
        )

        try WorktreeLifecyclePlanStore.write(expected, projectRoot: root)
        let loaded = try WorktreeLifecyclePlanStore.load(projectRoot: root)

        XCTAssertEqual(loaded, expected)
        let text = try String(
            contentsOfFile: WorktreeLifecyclePlanStore.path(projectRoot: root),
            encoding: .utf8
        )
        XCTAssertTrue(text.contains("[[setup_commands]]"))
        XCTAssertTrue(text.contains("command = '''"))
        XCTAssertTrue(text.contains(#"environment = { CACHE_DIR = ".burin/cache" }"#))
    }

    func testValidationRejectsUnsafeWorkingDirectoriesAndEmptyCommands() {
        let unsafe = WorktreeLifecycleCommand(id: "bad", label: "Bad", command: "true", workingDirectory: "../x")
        let empty = WorktreeLifecycleCommand(id: "empty", label: "Empty", command: "  ")

        XCTAssertEqual(
            WorktreeLifecyclePlanStore.validate(unsafe),
            "Command bad has unsafe working directory ../x."
        )
        XCTAssertEqual(
            WorktreeLifecyclePlanStore.validate(empty),
            "Command empty is empty."
        )
    }

    func testPlanValidationIgnoresDisabledDraftCommands() {
        let plan = WorktreeLifecyclePlan(
            setupCommands: [
                WorktreeLifecycleCommand(
                    id: "draft",
                    label: "Draft",
                    enabled: false,
                    command: "  ",
                    workingDirectory: "../tmp",
                    timeoutSeconds: 0
                )
            ]
        )

        XCTAssertEqual(WorktreeLifecyclePlanStore.validate(plan), [])
    }
}
