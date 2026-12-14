//
//  PersonaInstallerTests.swift
//  BurinCoreTests
//
//  Covers the install flow + override application: model override, budget
//  clamps, autonomy floor (clamp can only lower), schedule injection, and
//  repo-slug rewriting inside fixture payloads.
//

import XCTest
@testable import BurinCore

final class PersonaInstallerTests: XCTestCase {
    private var workspaceRoot: URL!
    private var projectRoot: URL!

    override func setUpWithError() throws {
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("PersonaInstallerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        workspaceRoot = scratch.appendingPathComponent("workspace")
        projectRoot = scratch.appendingPathComponent("project")
    }

    override func tearDownWithError() throws {
        if let parent = workspaceRoot?.deletingLastPathComponent() {
            try? FileManager.default.removeItem(at: parent)
        }
    }

    func testInstallToRepoWritesJsonAndAppearsInCatalog() throws {
        let installer = PersonaInstaller(
            projectRoot: { self.projectRoot.path },
            workspaceRoot: { self.workspaceRoot.path }
        )
        let template = PersonaCatalogTests.makeStubManifest(id: "merge_captain")
        let result = try installer.install(template, scope: .repo)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.path))
        let expected = projectRoot.appendingPathComponent(".burin/personas/merge_captain.json").path
        XCTAssertEqual(result.path, expected)
        XCTAssertEqual(result.manifest.installedFrom, "merge_captain")
    }

    func testInstallToWorkspaceWhenNoProjectOpen() throws {
        let installer = PersonaInstaller(
            projectRoot: { nil },
            workspaceRoot: { self.workspaceRoot.path }
        )
        let template = PersonaCatalogTests.makeStubManifest(id: "review_captain")
        let result = try installer.install(template, scope: .workspace)
        XCTAssertTrue(result.path.hasPrefix(workspaceRoot.path))
    }

    func testInstallRepoScopeWithoutProjectThrows() {
        let installer = PersonaInstaller(
            projectRoot: { nil },
            workspaceRoot: { self.workspaceRoot.path }
        )
        let template = PersonaCatalogTests.makeStubManifest(id: "oncall_captain")
        XCTAssertThrowsError(try installer.install(template, scope: .repo)) { error in
            XCTAssertEqual(error as? PersonaInstallError, .missingProjectRoot)
        }
    }

    func testModelOverrideAppliedWhenAllowed() throws {
        let installer = PersonaInstaller(
            projectRoot: { self.projectRoot.path },
            workspaceRoot: { self.workspaceRoot.path }
        )
        let template = PersonaCatalogTests.makeStubManifest(id: "merge_captain")
        let overrides = PersonaInstallOverrides(modelOverride: "claude-sonnet-4-6")
        let result = try installer.install(template, scope: .repo, overrides: overrides)
        XCTAssertEqual(result.manifest.modelPolicy.preferred, "claude-sonnet-4-6")
    }

    func testModelOverrideRejectedWhenPinned() throws {
        let installer = PersonaInstaller(
            projectRoot: { self.projectRoot.path },
            workspaceRoot: { self.workspaceRoot.path }
        )
        var template = PersonaCatalogTests.makeStubManifest(id: "merge_captain")
        template = PersonaManifest(
            id: template.id,
            name: template.name,
            description: template.description,
            version: template.version,
            iconName: template.iconName,
            pipeline: template.pipeline,
            autonomy: template.autonomy,
            sideEffect: template.sideEffect,
            riskyCapabilities: template.riskyCapabilities,
            triggers: template.triggers,
            tools: template.tools,
            budgets: template.budgets,
            modelPolicy: PersonaModelPolicy(preferred: "claude-haiku-4-5-20251001", allowOverride: false),
            handoffs: template.handoffs,
            contextPacks: template.contextPacks,
            evals: template.evals,
            receipts: template.receipts,
            fixtures: template.fixtures
        )
        let overrides = PersonaInstallOverrides(modelOverride: "claude-sonnet-4-6")
        XCTAssertThrowsError(try installer.install(template, scope: .repo, overrides: overrides))
    }

    func testAutonomyClampOnlyLowers() throws {
        let installer = PersonaInstaller(
            projectRoot: { self.projectRoot.path },
            workspaceRoot: { self.workspaceRoot.path }
        )
        var template = PersonaCatalogTests.makeStubManifest(id: "merge_captain")
        template = PersonaManifest(
            id: template.id, name: template.name, description: template.description,
            version: template.version, iconName: template.iconName, pipeline: template.pipeline,
            autonomy: .edit,
            sideEffect: template.sideEffect, riskyCapabilities: template.riskyCapabilities,
            triggers: template.triggers, tools: template.tools, budgets: template.budgets,
            modelPolicy: template.modelPolicy, handoffs: template.handoffs,
            contextPacks: template.contextPacks, evals: template.evals, receipts: template.receipts,
            fixtures: template.fixtures
        )
        let lower = try installer.install(template, scope: .repo, overrides: PersonaInstallOverrides(autonomyClamp: .read))
        XCTAssertEqual(lower.manifest.autonomy, .read)
        let raise = try installer.install(template, scope: .repo, overrides: PersonaInstallOverrides(autonomyClamp: .delete))
        // Clamp at .delete cannot raise above the manifest's .edit ceiling.
        XCTAssertEqual(raise.manifest.autonomy, .edit)
    }

    func testScheduleOverrideInjectsTrigger() throws {
        let installer = PersonaInstaller(
            projectRoot: { self.projectRoot.path },
            workspaceRoot: { self.workspaceRoot.path }
        )
        let template = PersonaCatalogTests.makeStubManifest(id: "oncall_captain")
        let result = try installer.install(template, scope: .repo, overrides: PersonaInstallOverrides(schedule: "*/15 * * * *"))
        XCTAssertTrue(
            result.manifest.triggers.contains(where: { $0.kind == .schedule && $0.value == "*/15 * * * *" }),
            "Schedule override should inject a schedule trigger"
        )
    }

    func testRepoSlugOverrideRewritesFixturePayload() throws {
        let installer = PersonaInstaller(
            projectRoot: { self.projectRoot.path },
            workspaceRoot: { self.workspaceRoot.path }
        )
        var template = PersonaCatalogTests.makeStubManifest(id: "merge_captain")
        template = PersonaManifest(
            id: template.id, name: template.name, description: template.description,
            version: template.version, iconName: template.iconName, pipeline: template.pipeline,
            autonomy: template.autonomy, sideEffect: template.sideEffect,
            riskyCapabilities: template.riskyCapabilities, triggers: template.triggers,
            tools: template.tools, budgets: template.budgets, modelPolicy: template.modelPolicy,
            handoffs: template.handoffs, contextPacks: template.contextPacks,
            evals: template.evals, receipts: template.receipts,
            fixtures: [
                PersonaFixture(
                    name: "smoke",
                    description: "smoke",
                    payload: .dict([
                        "merge_captain": .dict([
                            "repo": .string("example/repo"),
                            "auth": .dict(["mode": .string("gh_auth")])
                        ])
                    ])
                )
            ]
        )
        let result = try installer.install(
            template,
            scope: .repo,
            overrides: PersonaInstallOverrides(repoSlug: "example-org/example-repo")
        )
        let installedFixture = result.manifest.fixtures.first!
        guard case .dict(let payload) = installedFixture.payload,
              case .dict(let inner) = payload["merge_captain"] else {
            return XCTFail("Fixture payload should be a nested dict")
        }
        XCTAssertEqual(inner["repo"], .string("example-org/example-repo"))
    }

    func testUninstallRemovesPersistedFile() throws {
        let installer = PersonaInstaller(
            projectRoot: { self.projectRoot.path },
            workspaceRoot: { self.workspaceRoot.path }
        )
        let template = PersonaCatalogTests.makeStubManifest(id: "review_captain")
        let installed = try installer.install(template, scope: .repo)
        XCTAssertTrue(FileManager.default.fileExists(atPath: installed.path))
        try installer.uninstall(id: "review_captain", scope: .repo)
        XCTAssertFalse(FileManager.default.fileExists(atPath: installed.path))
    }
}
