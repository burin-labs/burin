//
//  ContextReadinessCrossSurfaceTests.swift
//  BurinCoreTests
//
//  The readiness model names every durable-context source it reports
//  (issue #800): a fixture project's artifacts and components must all
//  belong to a declared `ContextArtifactKind`.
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

    func testFixtureArtifactsAllHaveADeclaredKind() throws {
        let fixture = try writeFixtureProject()
        let captureReadiness = ProjectContextReadiness.capture(
            projectRoot: projectRoot,
            scanResult: fixture.scanResult,
            metadataStore: fixture.metadataStore
        )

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
}
