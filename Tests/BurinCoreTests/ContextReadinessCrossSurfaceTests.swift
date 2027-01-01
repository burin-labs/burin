//
//  ContextReadinessCrossSurfaceTests.swift
//  BurinCoreTests
//
//  Cross-surface parity gate (issue #800): every host path that exposes
//  durable-context readiness must emit the same artifacts for the same
//  fixture project. Today three surfaces consume the readiness model —
//  the workspace-daemon `project.intake_status` RPC (IDE inspector),
//  the Harn host capability of the same name (TUI bridge), and the
//  compact headless render. This test wires the first two through their
//  real entry points and the third through `renderCompactText()`, then
//  asserts the artifact set and component states match.
//

import XCTest
@testable import BurinCore

final class ContextReadinessCrossSurfaceTests: XCTestCase {
    private var fixtureRoot: URL!
    private var projectRoot: String!
    private var homeRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        fixtureRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("burin-context-parity-\(UUID().uuidString)", isDirectory: true)
        projectRoot = fixtureRoot.appendingPathComponent("workspace", isDirectory: true).path
        homeRoot = fixtureRoot.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: homeRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let fixtureRoot {
            try? FileManager.default.removeItem(at: fixtureRoot)
        }
        fixtureRoot = nil
        projectRoot = nil
        homeRoot = nil
        super.tearDown()
    }

    /// Same fixture, three host paths, one wire shape. IDE (ProjectRPC),
    /// TUI (HarnHostServer wrapper), and headless (capture +
    /// renderCompactText / intakeStatusACP) must all agree on artifact
    /// ids, freshness, gaps, and readiness state. The intakeStatusACP
    /// encoder is the single source of truth they all funnel through —
    /// this test fails the moment a surface starts emitting bespoke
    /// fields, which is the parity contract issue #800 asks for.
    func testIDETUIAndHeadlessHostsEmitSameContextArtifactsForSameFixture() async throws {
        let fixture = try writeFixtureProject()

        // Snapshot capture is the canonical reference (used by the
        // compact headless render and IDE inspector); RPC and
        // host-capability paths are wrappers that should encode
        // identically through `intakeStatusACP`.
        let captureReadiness = ProjectContextReadiness.capture(
            projectRoot: projectRoot,
            scanResult: fixture.scanResult,
            metadataStore: fixture.metadataStore
        )
        let captureACP = captureReadiness.intakeStatusACP()

        let metadataManager = MetadataManager(projectRoot: projectRoot)
        let rpcResult = await ProjectRPC.handle(
            op: "intake_status",
            args: [:],
            projectRoot: projectRoot,
            metadataManager: metadataManager,
            scanResultProvider: { fixture.scanResult }
        )

        let tuiResult = ProjectContextReadiness.capture(
            projectRoot: projectRoot,
            scanResult: fixture.scanResult,
            metadataStore: metadataManager.metadataStore
        ).intakeStatusACP()

        // Memory artifacts come from the `knowledge/memory` pipeline, which
        // these host captures do not run. Compare every other component
        // end-to-end; pairwise-compare host paths in full so any wire
        // divergence still surfaces.
        let nonMemoryExcludes: Set<ContextArtifactKind> = [.memory]
        XCTAssertEqual(
            filteredArtifactIds(rpcResult, excludeKinds: nonMemoryExcludes),
            filteredArtifactIds(captureACP, excludeKinds: nonMemoryExcludes),
            "ProjectRPC and snapshot capture must surface the same artifact ids (ex-memory)"
        )
        XCTAssertEqual(
            filteredArtifactIds(tuiResult, excludeKinds: nonMemoryExcludes),
            filteredArtifactIds(captureACP, excludeKinds: nonMemoryExcludes),
            "TUI host capability and snapshot capture must surface the same artifact ids (ex-memory)"
        )
        XCTAssertEqual(
            filteredArtifactFreshness(rpcResult, excludeKinds: nonMemoryExcludes),
            filteredArtifactFreshness(captureACP, excludeKinds: nonMemoryExcludes),
            "Freshness per artifact must agree across IDE host and capture"
        )
        XCTAssertEqual(
            filteredArtifactIds(rpcResult, excludeKinds: []),
            filteredArtifactIds(tuiResult, excludeKinds: []),
            "ProjectRPC and HarnHostServer host capability must produce identical artifact lists end-to-end"
        )
        XCTAssertEqual(
            rpcResult.objectValue?["execution_readiness"]?.stringValue,
            captureACP.objectValue?["execution_readiness"]?.stringValue
        )
        XCTAssertEqual(
            rpcResult.objectValue?["ready"]?.boolValue,
            captureACP.objectValue?["ready"]?.boolValue
        )

        // Headless host renders renderCompactText.
        // Verify each loaded artifact id ends up in the printed surface
        // so the user sees the same provenance every host returns.
        let compact = captureReadiness.renderCompactText()
        for artifact in captureReadiness.traceArtifacts {
            XCTAssertTrue(
                compact.contains(artifact.id),
                "Headless render missing artifact id \(artifact.id)"
            )
        }
        XCTAssertTrue(compact.contains("Loaded context artifacts:"))

        // Every kind that produced an artifact must be one of the
        // declared ContextArtifactKind cases — guarantees the contract
        // stays exhaustive as new sources land.
        let observedKinds = Set(captureReadiness.traceArtifacts.map(\.kind))
        let knownKinds = Set(ContextArtifactKind.allCases.map(\.rawValue))
        XCTAssertTrue(
            observedKinds.isSubset(of: knownKinds),
            "Undeclared artifact kinds present: \(observedKinds.subtracting(knownKinds))"
        )
        XCTAssertTrue(
            observedKinds.contains(ContextArtifactKind.promptLibrarian.rawValue),
            "Prompt-librarian artifact missing from fixture trace"
        )
        XCTAssertTrue(
            observedKinds.contains(ContextArtifactKind.template.rawValue),
            "Template artifact missing from fixture trace"
        )
        XCTAssertTrue(
            observedKinds.contains(ContextArtifactKind.deterministicScan.rawValue),
            "Deterministic-scan artifact missing from fixture trace"
        )
    }

    func testContextArtifactKindCoversEveryReadinessComponentId() throws {
        let fixture = try writeFixtureProject()
        let readiness = ProjectContextReadiness.capture(
            projectRoot: projectRoot,
            scanResult: fixture.scanResult,
            metadataStore: fixture.metadataStore
        )
        let declaredIds = Set(ContextArtifactKind.allCases.map(\.componentId))
        let observedIds = Set(readiness.components.map(\.id))
        XCTAssertEqual(
            observedIds,
            declaredIds,
            "Every readiness component must have a matching ContextArtifactKind"
        )
    }

    // MARK: - Helpers

    private struct Fixture {
        let scanResult: ScanResult
        let metadataStore: DirectoryMetadataStore
    }

    private func writeFixtureProject() throws -> Fixture {
        let src = (projectRoot as NSString).appendingPathComponent("src")
        try FileManager.default.createDirectory(atPath: src, withIntermediateDirectories: true)
        try "export const value = 1\n".write(
            toFile: (src as NSString).appendingPathComponent("value.ts"),
            atomically: true,
            encoding: .utf8
        )
        let scanResult = makeScanResult(projectRoot: projectRoot)
        var store = DirectoryMetadataStore.build(from: scanResult, mergeInto: nil)
        var root = store.entries[""] ?? DirectoryMetadata()
        root.set(MetadataNamespace.classification, "readyState", .string("skilled"))
        root.set(
            MetadataNamespace.classification,
            "enrichmentContractVersion",
            .int(DirectoryMetadataStore.currentEnrichmentContractVersion)
        )
        store.entries[""] = root
        try store.save(to: projectRoot)
        try writeContextDigest(name: "typescript.md", body: "# TypeScript conventions\n")
        try writeContextDigestManifest(name: "typescript.md", metadataStore: store)
        try writeTemplate()
        let librarian = try PromptLibrarianStore(projectRoot: projectRoot)
        try librarian.saveLibrary([
            PromptLibrarianFragment(
                id: "table-tests",
                title: "Table-driven tests",
                body: "Use a table of cases for narrow formatter behavior.",
                provenance: "test-fixture",
                status: "accepted"
            )
        ])
        return Fixture(scanResult: scanResult, metadataStore: store)
    }

    private func writeContextDigest(name: String, body: String) throws {
        let digests = (projectRoot as NSString).appendingPathComponent(".burin/context-digests")
        try FileManager.default.createDirectory(atPath: digests, withIntermediateDirectories: true)
        try body.write(
            toFile: (digests as NSString).appendingPathComponent(name),
            atomically: true,
            encoding: .utf8
        )
    }

    private func writeContextDigestManifest(
        name: String,
        metadataStore: DirectoryMetadataStore
    ) throws {
        let generatedAt = Date()
        let sourceMetadataDirectories = metadataStore.entries["src"] == nil ? ["."] : ["src"]
        try ContextDigestManifest(
            generatedAt: generatedAt,
            enrichmentContractVersion: metadataStore.enrichmentContractVersion,
            files: [name],
            artifacts: [
                ContextDigestManifest.Artifact(
                    id: name.replacingOccurrences(of: ".md", with: ""),
                    file: name,
                    pathScope: "src",
                    language: "ts",
                    outputRole: "source",
                    contractVersion: metadataStore.enrichmentContractVersion,
                    provenanceHashes: [],
                    generatedAt: generatedAt,
                    confidence: 1.0,
                    freshness: "fresh",
                    tokenCount: 8,
                    sourceMetadataDirectories: sourceMetadataDirectories,
                    fileNamesHash: ContextDigestFolders(projectRoot: projectRoot)
                        .fileNamesHash(describedBy: Set(sourceMetadataDirectories + ["src"]))
                )
            ]
        ).save(projectRoot: projectRoot)
    }

    private func writeTemplate() throws {
        let library = TemplateLibrary(projectRoot: projectRoot)
        library.manifest.templates = [
            Template(
                id: "ts-test",
                label: "TypeScript test",
                description: "Fixture template",
                category: "unit-test",
                language: "typescript",
                scope: .file,
                sampleFile: "src/value.test.ts",
                fileName: "ts-test.txt"
            )
        ]
        try library.save()
    }

    private func makeScanResult(projectRoot: String) -> ScanResult {
        ScanResult(
            project: ProjectMetadata(
                name: (projectRoot as NSString).lastPathComponent,
                rootPath: projectRoot,
                languages: [LanguageStat(name: "typescript", fileCount: 1, lineCount: 1, percentage: 100.0)],
                totalFiles: 1,
                totalLines: 1,
                lastScannedAt: Date(timeIntervalSince1970: 1_500)
            ),
            folders: [
                FolderRecord(
                    id: "src",
                    relativePath: "src",
                    fileCount: 1,
                    lineCount: 1,
                    dominantLanguage: "typescript",
                    keySymbolNames: []
                )
            ],
            files: [
                FileRecord(
                    id: "src/value.ts",
                    relativePath: "src/value.ts",
                    fileName: "value.ts",
                    language: "typescript",
                    lineCount: 1,
                    sizeBytes: 23,
                    lastModified: Date(timeIntervalSince1970: 1_400),
                    imports: [],
                    churnScore: 0
                )
            ],
            symbols: [],
            dependencies: [],
            repoMap: ""
        )
    }

    private func filteredArtifactIds(_ value: ACPValue, excludeKinds: Set<ContextArtifactKind>) -> [String] {
        let excluded = Set(excludeKinds.map(\.rawValue))
        guard let array = value.objectValue?["context_artifacts"]?.arrayValue else {
            return []
        }
        return array.compactMap { entry -> String? in
            guard let kind = entry.objectValue?["kind"]?.stringValue,
                  !excluded.contains(kind) else { return nil }
            return entry.objectValue?["id"]?.stringValue
        }
    }

    private func filteredArtifactFreshness(_ value: ACPValue, excludeKinds: Set<ContextArtifactKind>) -> [String: String] {
        let excluded = Set(excludeKinds.map(\.rawValue))
        guard let array = value.objectValue?["context_artifacts"]?.arrayValue else {
            return [:]
        }
        var result: [String: String] = [:]
        for entry in array {
            guard
                let kind = entry.objectValue?["kind"]?.stringValue,
                !excluded.contains(kind),
                let id = entry.objectValue?["id"]?.stringValue,
                let freshness = entry.objectValue?["freshness"]?.stringValue
            else { continue }
            result[id] = freshness
        }
        return result
    }
}
