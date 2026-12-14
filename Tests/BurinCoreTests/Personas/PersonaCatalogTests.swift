//
//  PersonaCatalogTests.swift
//  BurinCoreTests
//
//  Covers local manifest loading and source merging for the persona manager.
//

import XCTest
@testable import BurinCore

final class PersonaCatalogTests: XCTestCase {
    private var workspaceRoot: URL!
    private var projectRoot: URL!

    override func setUpWithError() throws {
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("PersonaCatalogTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        workspaceRoot = scratch.appendingPathComponent("workspace")
        projectRoot = scratch.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let parent = workspaceRoot?.deletingLastPathComponent() {
            try? FileManager.default.removeItem(at: parent)
        }
    }

    // MARK: - Harn package personas

    func testHarnCatalogShipsThreeSeededPersonas() {
        let catalog = PersonaCatalog(
            projectRoot: { nil },
            packageLoader: StaticPersonaPackageLoader(Self.seededPersonas())
        )
        let bundled = catalog.loadFromPackage()
        let ids = Set(bundled.map { $0.id })
        XCTAssertTrue(ids.contains("merge_captain"), "merge_captain package should be present")
        XCTAssertTrue(ids.contains("review_captain"), "review_captain package should be present")
        XCTAssertTrue(ids.contains("oncall_captain"), "oncall_captain package should be present")
        XCTAssertGreaterThanOrEqual(bundled.count, 3, "Harn catalog must seed at least 3 templates")
    }

    func testHarnManifestsExposeRequiredFields() throws {
        let catalog = PersonaCatalog(
            projectRoot: { nil },
            packageLoader: StaticPersonaPackageLoader(Self.seededPersonas())
        )
        let bundled = catalog.loadFromPackage()
        for manifest in bundled {
            XCTAssertFalse(manifest.name.isEmpty, "\(manifest.id) has no name")
            XCTAssertFalse(manifest.pipeline.isEmpty, "\(manifest.id) has no pipeline")
            XCTAssertFalse(manifest.fixtures.isEmpty, "\(manifest.id) bundles no fixtures")
            XCTAssertEqual(manifest.source, .package, "Harn persona should be tagged .package")
        }
    }

    // MARK: - Repo / workspace overrides

    func testRepoLocalManifestOverridesHarnPackage() throws {
        let catalog = PersonaCatalog(
            projectRoot: { self.projectRoot.path },
            workspaceRoot: { self.workspaceRoot.path },
            packageLoader: StaticPersonaPackageLoader(Self.seededPersonas())
        )

        // Plant a repo-local override of merge_captain with a bumped version.
        let bundled = catalog.loadFromPackage().first(where: { $0.id == "merge_captain" })!
        let overridden = PersonaManifest(
            id: bundled.id,
            name: "Merge Captain (repo)",
            description: bundled.description,
            version: "9.9.9",
            iconName: bundled.iconName,
            pipeline: bundled.pipeline,
            autonomy: bundled.autonomy,
            sideEffect: bundled.sideEffect,
            riskyCapabilities: bundled.riskyCapabilities,
            triggers: bundled.triggers,
            tools: bundled.tools,
            budgets: bundled.budgets,
            modelPolicy: bundled.modelPolicy,
            handoffs: bundled.handoffs,
            contextPacks: bundled.contextPacks,
            evals: bundled.evals,
            receipts: bundled.receipts,
            fixtures: bundled.fixtures,
            harnPackage: bundled.harnPackage,
            source: .repo,
            installedFrom: bundled.id
        )
        let dir = projectRoot.appendingPathComponent(".burin/personas")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try PersonaCatalog.encoder.encode(overridden)
        try data.write(to: dir.appendingPathComponent("merge_captain.json"))

        let snapshot = catalog.loadLocalSnapshot(workspaceTrust: .trusted)
        let mergeCaptain = snapshot.personas.first(where: { $0.id == "merge_captain" })
        XCTAssertEqual(mergeCaptain?.name, "Merge Captain (repo)")
        XCTAssertEqual(mergeCaptain?.version, "9.9.9")
        XCTAssertEqual(mergeCaptain?.source, .repo, "Repo-local should win over Harn package")
    }

    func testUntrustedWorkspaceSkipsRepoPersonas() throws {
        let catalog = PersonaCatalog(
            projectRoot: { self.projectRoot.path },
            packageLoader: StaticPersonaPackageLoader(Self.seededPersonas())
        )
        let dir = projectRoot.appendingPathComponent(".burin/personas")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let repoPersona = Self.makeStubManifest(id: "repo_only", source: .repo)
        try PersonaCatalog.encoder.encode(repoPersona).write(to: dir.appendingPathComponent("repo_only.json"))

        let snapshot = catalog.loadLocalSnapshot(workspaceTrust: .untrusted)

        XCTAssertFalse(snapshot.personas.contains(where: { $0.id == "repo_only" }))
    }

    // MARK: - Helpers

    static func makeStubManifest(id: String, source: PersonaSource = .package) -> PersonaManifest {
        PersonaManifest(
            id: id,
            name: id.replacingOccurrences(of: "_", with: " ").capitalized,
            description: "Stub",
            version: "0.0.1",
            iconName: "person",
            pipeline: "agents/\(id)",
            autonomy: .read,
            sideEffect: .none,
            riskyCapabilities: [],
            triggers: [PersonaTrigger(kind: .manual, label: "Manual")],
            tools: ["gh"],
            budgets: PersonaBudgets(),
            modelPolicy: PersonaModelPolicy(preferred: "claude-haiku-4-5-20251001"),
            handoffs: [],
            contextPacks: [],
            evals: [],
            receipts: PersonaReceiptPolicy(required: false),
            fixtures: [],
            source: source
        )
    }

    private static func seededPersonas() -> [PersonaManifest] {
        [
            makeStubManifest(id: "merge_captain"),
            makeStubManifest(id: "review_captain"),
            makeStubManifest(id: "oncall_captain")
        ]
    }
}
