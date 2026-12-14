//
//  PersonaManagerViewTests.swift
//  BurinAppTests
//
//  ViewInspector exercise of the persona manager UI: library renders source
//  sections, detail surfaces manifest fields, install sheet writes overrides,
//  fixture-run sheet renders transcript/handoffs/receipt, and no unavailable
//  Cloud persona-sync controls are presented.
//

import Foundation
import SwiftUI
import ViewInspector
import XCTest
import BurinCore
@testable import BurinApp

@MainActor
final class PersonaManagerViewTests: XCTestCase {
    private var scratch: URL!
    private var projectRoot: URL!
    private var workspaceRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        scratch = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("PersonaManagerViewTests-\(UUID().uuidString)")
        projectRoot = scratch.appendingPathComponent("project")
        workspaceRoot = scratch.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: scratch)
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func makeStore(includeRepo: Bool = false) throws -> PersonaManagerStore {
        let manager = PersonaManager(
            projectRoot: { self.projectRoot.path },
            executor: SyntheticPersonaPipelineExecutor(),
            packageLoader: StaticPersonaPackageLoader(PersonaCatalogTestsStubFactory.seededPersonas())
        )
        if includeRepo {
            // Plant a repo-local manifest so the Repository section renders.
            let template = PersonaCatalogTestsStubFactory.stub(id: "merge_captain", source: .repo)
            try manager.installer.install(template, scope: .repo)
        }
        return PersonaManagerStore(manager: manager, workspaceTrust: .trusted)
    }

    // MARK: - Library

    func testManagerLibraryRendersHarnPersonas() throws {
        let store = try makeStore()
        let view = PersonaManagerView(store: store)
        let labels = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        for manifest in PersonaCatalogTestsStubFactory.seededPersonas() {
            XCTAssertTrue(labels.contains(manifest.name), "\(manifest.id) should be visible")
        }
    }

    func testManagerDoesNotAdvertiseUnavailableCloudPersonaSync() throws {
        let store = try makeStore()
        let view = PersonaManagerView(store: store)
        let labels = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertFalse(labels.contains(where: { $0.localizedCaseInsensitiveContains("cloud") }))
    }

    // MARK: - Detail

    func testDetailViewSurfacesManifestFields() throws {
        let manifest = PersonaCatalogTestsStubFactory.detailedStub()
        let view = PersonaDetailView(
            manifest: manifest,
            onInstall: {},
            onUninstall: { _ in },
            onRunFixture: { _ in }
        )
        let labels = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(labels.contains(manifest.name))
        XCTAssertTrue(labels.contains("v\(manifest.version)"))
        for capability in manifest.riskyCapabilities {
            XCTAssertTrue(labels.contains(capability))
        }
    }

    // MARK: - Install

    func testInstallSheetPersistsOverrideAndUpdatesSnapshot() throws {
        let store = try makeStore()
        guard let template = store.snapshot.bySource(.package).first(where: { $0.id == "merge_captain" }) else {
            return XCTFail("merge_captain not found")
        }
        let result = store.install(
            template,
            scope: .repo,
            overrides: PersonaInstallOverrides(
                modelOverride: "claude-sonnet-4-6",
                maxTurns: 99,
                schedule: "0 0 * * *",
                repoSlug: "example-org/example-repo"
            )
        )
        XCTAssertNotNil(result, "Install should succeed in writable scratch dir")
        XCTAssertEqual(result?.manifest.modelPolicy.preferred, "claude-sonnet-4-6")
        XCTAssertEqual(result?.manifest.budgets.maxTurns, 99)
        // After install, the repo source snapshot should include the manifest.
        XCTAssertTrue(
            store.snapshot.bySource(.repo).contains(where: { $0.id == "merge_captain" }),
            "Repo section should now contain the installed manifest"
        )
    }

    // MARK: - Fixture run

    func testFixtureRunSheetPopulatesTranscriptAndHandoffs() async throws {
        let store = try makeStore()
        guard let manifest = store.snapshot.bySource(.package).first(where: { $0.id == "merge_captain" }) else {
            return XCTFail("merge_captain not found")
        }
        guard let fixture = manifest.fixtures.first else {
            return XCTFail("merge_captain has no fixtures")
        }
        await store.runFixture(manifest, fixtureName: fixture.name)
        let result = try XCTUnwrap(store.lastFixtureRun)
        XCTAssertFalse(result.transcript.isEmpty, "Synthetic executor should produce transcript lines")
        XCTAssertEqual(result.status, "completed")
        XCTAssertFalse(result.handoffs.isEmpty, "Synthetic executor should fill the manifest's declared handoffs")
        // Receipt should have token-shaped fields redacted.
        let pretty = String(describing: result.receipt)
        XCTAssertFalse(pretty.contains("ghp_REDACT_ME_PLEASE"), "Synthetic receipt token should never appear unredacted")
    }
}

/// Avoid name collisions with the BurinCoreTests target by namespacing the
/// stub-manifest factory locally.
enum PersonaCatalogTestsStubFactory {
    static func seededPersonas() -> [PersonaManifest] {
        [
            detailedStub(),
            stub(id: "review_captain"),
            stub(id: "oncall_captain")
        ]
    }

    static func stub(id: String, source: PersonaSource = .package) -> PersonaManifest {
        PersonaManifest(
            id: id, name: id.replacingOccurrences(of: "_", with: " ").capitalized,
            description: "Stub", version: "0.0.1", iconName: "person",
            pipeline: "agents/\(id)", autonomy: .read, sideEffect: .none,
            riskyCapabilities: [], triggers: [PersonaTrigger(kind: .manual, label: "Manual")],
            tools: ["gh"], budgets: PersonaBudgets(),
            modelPolicy: PersonaModelPolicy(preferred: "claude-haiku-4-5-20251001"),
            handoffs: [], contextPacks: [], evals: [],
            receipts: PersonaReceiptPolicy(required: false), fixtures: [],
            source: source
        )
    }

    static func detailedStub() -> PersonaManifest {
        PersonaManifest(
            id: "merge_captain", name: "Merge Captain", description: "Test",
            version: "1.2.3", iconName: "arrow.triangle.merge",
            pipeline: "harn-persona://merge_captain",
            autonomy: .edit, sideEffect: .external,
            riskyCapabilities: ["github.merge_queue.enqueue"],
            triggers: [
                PersonaTrigger(kind: .manual, label: "Run from sidebar"),
                PersonaTrigger(kind: .event, label: "On PR opened", value: "pull_request.opened")
            ],
            tools: ["github", "ci"],
            budgets: PersonaBudgets(maxTurns: 12, maxTokens: 60_000, maxUSD: 1.5),
            modelPolicy: PersonaModelPolicy(preferred: "claude-haiku-4-5-20251001", fallback: "claude-sonnet-4-6"),
            handoffs: [PersonaHandoff(name: "merge_receipt", description: "Receipt")],
            contextPacks: [PersonaContextPack(name: "open_pull_requests", description: "Open PRs")],
            evals: [PersonaEvalReference(name: "merge_captain_smoke", path: "personas/merge_captain/evals/merge_captain_smoke.json")],
            receipts: PersonaReceiptPolicy(required: true, redactPaths: ["merge_captain.auth.token"]),
            fixtures: [
                PersonaFixture(
                    name: "single_green_pr",
                    description: "One green PR",
                    payload: .dict([:]),
                    estimatedCostCents: 2
                )
            ]
        )
    }
}
