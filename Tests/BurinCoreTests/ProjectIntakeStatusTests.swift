import BurinHostCoreBindings
import XCTest
@testable import BurinCore

final class ProjectIntakeStatusTests: XCTestCase {
    private var tempDir: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = NSTemporaryDirectory() + "burin-intake-status-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tempDir)
        super.tearDown()
    }

    func testCaptureReportsNeedsEnrichmentForFreshlyScannedProject() throws {
        try FileManager.default.createDirectory(
            atPath: (tempDir as NSString).appendingPathComponent("src"),
            withIntermediateDirectories: true
        )
        try "export const value = 1\n".write(
            toFile: (tempDir as NSString).appendingPathComponent("src/value.ts"),
            atomically: true,
            encoding: .utf8
        )

        let scanResult = makeFixtureScanResult(projectRoot: tempDir)
        let status = ProjectIntakeStatus.capture(projectRoot: tempDir, scanResult: scanResult)

        XCTAssertTrue(status.hasScanResult)
        XCTAssertEqual(status.fileCount, 1)
        XCTAssertEqual(status.metadataMissingCount, 0)
        XCTAssertEqual(status.metadataStaleCount, 0)
        XCTAssertEqual(status.metadataGapCount, 0)
        XCTAssertEqual(status.metadataReadyState, "scanned")
        XCTAssertTrue(status.needsEnrichment)
        XCTAssertFalse(status.skillsExist)
        XCTAssertFalse(status.skillsReady)
        XCTAssertFalse(status.readyForExecution)
    }

    func testStaleContextDigestsDoNotSatisfyFreshReadiness() throws {
        try FileManager.default.createDirectory(
            atPath: (tempDir as NSString).appendingPathComponent("src"),
            withIntermediateDirectories: true
        )
        try "export const value = 1\n".write(
            toFile: (tempDir as NSString).appendingPathComponent("src/value.ts"),
            atomically: true,
            encoding: .utf8
        )
        // Records the path rules. A digest from before them would be thrown away.
        _ = prepareDefaultHarnStateDirectory(projectRoot: tempDir)
        let digestsDir = (tempDir as NSString).appendingPathComponent(".burin/context-digests")
        try FileManager.default.createDirectory(atPath: digestsDir, withIntermediateDirectories: true)
        try "# old generated digest\n".write(
            toFile: (digestsDir as NSString).appendingPathComponent("typescript.md"),
            atomically: true,
            encoding: .utf8
        )
        try "# a note of the person's own\n".write(
            toFile: (digestsDir as NSString).appendingPathComponent("note.md"),
            atomically: true,
            encoding: .utf8
        )
        try ContextDigestManifest(
            enrichmentContractVersion: DirectoryMetadataStore.currentEnrichmentContractVersion,
            files: ["typescript.md"]
        ).save(projectRoot: tempDir)

        let scanResult = makeFixtureScanResult(projectRoot: tempDir)
        let status = ProjectIntakeStatus.capture(projectRoot: tempDir, scanResult: scanResult)

        XCTAssertEqual(status.metadataReadyState, "scanned")
        XCTAssertTrue(status.needsEnrichment)
        XCTAssertEqual(status.contextDigestCount, 1)
        XCTAssertEqual(status.staleContextDigestCount, 1)
        XCTAssertEqual(status.skillCount, 0)
        XCTAssertTrue(status.skillsExist)
        XCTAssertFalse(status.skillsReady)
        XCTAssertTrue(status.shouldAttemptEnrichment)
        XCTAssertFalse(status.readyForExecution)
    }

    func testDotRootManifestProvenanceCanSatisfyFreshReadiness() throws {
        let digestsDir = (tempDir as NSString).appendingPathComponent(".burin/context-digests")
        try FileManager.default.createDirectory(atPath: digestsDir, withIntermediateDirectories: true)
        try "# root generated digest\n".write(
            toFile: (digestsDir as NSString).appendingPathComponent("typescript.md"),
            atomically: true,
            encoding: .utf8
        )

        var store = DirectoryMetadataStore()
        var root = DirectoryMetadata()
        root.structureHash = "root-structure"
        root.contentHash = "root-content"
        store.entries["."] = root
        try ContextDigestManifest(
            generatedAt: Date(),
            enrichmentContractVersion: store.enrichmentContractVersion,
            files: ["typescript.md"],
            artifacts: [
                ContextDigestManifest.Artifact(
                    id: "typescript",
                    file: "typescript.md",
                    pathScope: ".",
                    language: "ts",
                    outputRole: "source",
                    contractVersion: store.enrichmentContractVersion,
                    provenanceHashes: [
                        ContextDigestManifest.ProvenanceHash(
                            directory: ".",
                            structureHash: "root-structure",
                            contentHash: "root-content"
                        )
                    ],
                    generatedAt: Date(),
                    confidence: 1.0,
                    freshness: "fresh",
                    tokenCount: 8,
                    sourceMetadataDirectories: ["."],
                    fileNamesHash: ContextDigestFolders(projectRoot: tempDir)
                        .fileNamesHash(describedBy: Set(["."]))
                )
            ]
        ).save(projectRoot: tempDir)

        let inventory = ContextDigestInventory.capture(projectRoot: tempDir, metadataStore: store)

        XCTAssertEqual(inventory.freshNames, ["typescript.md"])
        XCTAssertEqual(inventory.staleNames, [])
    }

    func testCaptureReportsReadyExecutionWhenSharedInputsArePresent() throws {
        try FileManager.default.createDirectory(
            atPath: (tempDir as NSString).appendingPathComponent("src"),
            withIntermediateDirectories: true
        )
        try "export const value = 1\n".write(
            toFile: (tempDir as NSString).appendingPathComponent("src/value.ts"),
            atomically: true,
            encoding: .utf8
        )

        let scanResult = makeFixtureScanResult(projectRoot: tempDir)
        var store = DirectoryMetadataStore.load(from: tempDir) ?? DirectoryMetadataStore.build(from: scanResult)
        var root = store.entries[""] ?? DirectoryMetadata()
        root.set(MetadataNamespace.classification, "readyState", .string("skilled"))
        root.set(
            MetadataNamespace.classification,
            "enrichmentContractVersion",
            .int(DirectoryMetadataStore.currentEnrichmentContractVersion)
        )
        store.entries[""] = root
        try store.save(to: tempDir)

        let digestsDir = (tempDir as NSString).appendingPathComponent(".burin/context-digests")
        try FileManager.default.createDirectory(atPath: digestsDir, withIntermediateDirectories: true)
        try "# generated digest\n".write(
            toFile: (digestsDir as NSString).appendingPathComponent("typescript.md"),
            atomically: true,
            encoding: .utf8
        )
        try writeContextDigestManifest(digestName: "typescript.md", metadataStore: store)

        let library = TemplateLibrary(projectRoot: tempDir)
        library.manifest.templates = [
            Template(
                id: "ts-test",
                label: "TypeScript test",
                description: "Fixture",
                category: "unit-test",
                language: "typescript",
                scope: .file,
                sampleFile: "src/value.test.ts",
                fileName: "ts-test.txt"
            )
        ]
        try library.save()

        let status = ProjectIntakeStatus.capture(projectRoot: tempDir, scanResult: scanResult)

        XCTAssertEqual(status.metadataReadyState, "skilled")
        XCTAssertEqual(status.executionReadiness, "ready")
        XCTAssertEqual(status.contextDigestCount, 1)
        XCTAssertEqual(status.freshContextDigestCount, 1)
        XCTAssertEqual(status.staleContextDigestCount, 0)
        XCTAssertEqual(status.contextDigestMissingCount, 0)
        XCTAssertEqual(status.skillCount, 1)
        XCTAssertTrue(status.skillsExist)
        XCTAssertTrue(status.skillsReady)
        XCTAssertEqual(status.templateCount, 1)
        XCTAssertTrue(status.templatesReady)
        XCTAssertTrue(status.readyForExecution)
    }

    func testCaptureReportsReadyWithGapsWhenEnrichmentFailedForDirectory() throws {
        try FileManager.default.createDirectory(
            atPath: (tempDir as NSString).appendingPathComponent("src"),
            withIntermediateDirectories: true
        )
        try "export const value = 1\n".write(
            toFile: (tempDir as NSString).appendingPathComponent("src/value.ts"),
            atomically: true,
            encoding: .utf8
        )

        let scanResult = makeFixtureScanResult(projectRoot: tempDir)
        var store = DirectoryMetadataStore.load(from: tempDir) ?? DirectoryMetadataStore.build(from: scanResult)

        var root = store.entries[""] ?? DirectoryMetadata()
        root.set(MetadataNamespace.classification, "readyState", .string("ready_with_gaps"))
        root.set(
            MetadataNamespace.classification,
            "enrichmentContractVersion",
            .int(DirectoryMetadataStore.currentEnrichmentContractVersion)
        )
        root.set(MetadataNamespace.classification, "enrichmentFailureCount", .int(1))
        root.set(
            MetadataNamespace.classification,
            "enrichmentFailureDirs",
            .list([.string("src")])
        )
        store.entries[""] = root

        var src = store.entries["src"] ?? DirectoryMetadata()
        src.set(MetadataNamespace.classification, "enrichmentFailed", .bool(true))
        src.set(MetadataNamespace.enrichment, "lastStatus", .string("failed"))
        src.set(MetadataNamespace.enrichment, "lastError", .string("schema validation failed"))
        store.entries["src"] = src
        try store.save(to: tempDir)

        let digestsDir = (tempDir as NSString).appendingPathComponent(".burin/context-digests")
        try FileManager.default.createDirectory(atPath: digestsDir, withIntermediateDirectories: true)
        try "# generated digest\n".write(
            toFile: (digestsDir as NSString).appendingPathComponent("typescript.md"),
            atomically: true,
            encoding: .utf8
        )
        try writeContextDigestManifest(digestName: "typescript.md", metadataStore: store)

        let library = TemplateLibrary(projectRoot: tempDir)
        library.manifest.templates = [
            Template(
                id: "ts-test",
                label: "TypeScript test",
                description: "Fixture",
                category: "unit-test",
                language: "typescript",
                scope: .file,
                sampleFile: "src/value.test.ts",
                fileName: "ts-test.txt"
            )
        ]
        try library.save()

        let status = ProjectIntakeStatus.capture(projectRoot: tempDir, scanResult: scanResult)

        XCTAssertEqual(status.metadataReadyState, "ready_with_gaps")
        XCTAssertEqual(status.metadataGapCount, 1)
        XCTAssertEqual(status.metadataStaleCount, 0)
        XCTAssertEqual(status.enrichmentFailureCount, 1)
        XCTAssertEqual(status.executionReadiness, "ready_with_gaps")
        XCTAssertFalse(status.needsEnrichment)
        XCTAssertTrue(status.skillsExist)
        XCTAssertTrue(status.skillsReady)
        XCTAssertTrue(status.shouldAttemptEnrichment)
        XCTAssertFalse(status.readyForExecution)
    }

    func testCaptureReportsMissingCountsSeparately() {
        let status = ProjectIntakeStatus.capture(projectRoot: tempDir, scanResult: nil)

        XCTAssertEqual(status.metadataEntryCount, 0)
        XCTAssertEqual(status.metadataMissingCount, 1)
        XCTAssertEqual(status.metadataStaleCount, 0)
        XCTAssertEqual(status.metadataGapCount, 0)
        XCTAssertEqual(status.contextDigestCount, 0)
        XCTAssertEqual(status.contextDigestMissingCount, 1)
        XCTAssertEqual(status.staleContextDigestCount, 0)
    }

    func testCaptureReportsStaleMetadataSeparatelyFromGapsAndMissing() throws {
        try FileManager.default.createDirectory(
            atPath: (tempDir as NSString).appendingPathComponent("src"),
            withIntermediateDirectories: true
        )
        try "export const value = 1\n".write(
            toFile: (tempDir as NSString).appendingPathComponent("src/value.ts"),
            atomically: true,
            encoding: .utf8
        )

        var scanResult = makeRawScanResult(projectRoot: tempDir)
        scanResult.project.lastScannedAt = Date(timeIntervalSince1970: 2_000)
        var store = DirectoryMetadataStore.build(from: scanResult, mergeInto: nil)
        store.generatedAt = Date(timeIntervalSince1970: 1_000)

        let status = ProjectIntakeStatus.capture(
            projectRoot: tempDir,
            scanResult: scanResult,
            metadataStore: store
        )

        XCTAssertEqual(status.metadataMissingCount, 0)
        XCTAssertEqual(status.metadataStaleCount, store.entries.count)
        XCTAssertEqual(status.metadataGapCount, 0)
        XCTAssertEqual(status.executionReadiness, "blocked")
    }

    func testCaptureExcludesStaleContextDigestsFromSkillReadiness() throws {
        try FileManager.default.createDirectory(
            atPath: (tempDir as NSString).appendingPathComponent("src"),
            withIntermediateDirectories: true
        )
        try "export const value = 1\n".write(
            toFile: (tempDir as NSString).appendingPathComponent("src/value.ts"),
            atomically: true,
            encoding: .utf8
        )

        let scanResult = makeFixtureScanResult(projectRoot: tempDir)
        var store = DirectoryMetadataStore.load(from: tempDir) ?? DirectoryMetadataStore.build(from: scanResult)
        var root = store.entries[""] ?? DirectoryMetadata()
        root.set(MetadataNamespace.classification, "readyState", .string("skilled"))
        root.set(
            MetadataNamespace.classification,
            "enrichmentContractVersion",
            .int(DirectoryMetadataStore.currentEnrichmentContractVersion)
        )
        store.entries[""] = root
        try store.save(to: tempDir)

        let digestsDir = (tempDir as NSString).appendingPathComponent(".burin/context-digests")
        try FileManager.default.createDirectory(atPath: digestsDir, withIntermediateDirectories: true)
        let digestName = "typescript.md"
        try "# generated digest\n".write(
            toFile: (digestsDir as NSString).appendingPathComponent(digestName),
            atomically: true,
            encoding: .utf8
        )
        try ContextDigestManifest(
            enrichmentContractVersion: DirectoryMetadataStore.currentEnrichmentContractVersion,
            files: [digestName]
        ).save(projectRoot: tempDir)

        let status = ProjectIntakeStatus.capture(projectRoot: tempDir, scanResult: scanResult)

        XCTAssertEqual(status.contextDigestCount, 1)
        XCTAssertEqual(status.freshContextDigestCount, 0)
        XCTAssertEqual(status.staleContextDigestCount, 1)
        XCTAssertEqual(status.skillCount, 0)
        XCTAssertFalse(status.skillsReady)
        XCTAssertFalse(status.readyForExecution)
    }

    private func writeContextDigestManifest(
        digestName: String,
        metadataStore: DirectoryMetadataStore,
        pathScope: String = "src"
    ) throws {
        let generatedAt = Date()
        let sourceMetadataDirectories = metadataStore.entries[pathScope] == nil ? ["."] : [pathScope]
        try ContextDigestManifest(
            generatedAt: generatedAt,
            enrichmentContractVersion: metadataStore.enrichmentContractVersion,
            files: [digestName],
            artifacts: [
                ContextDigestManifest.Artifact(
                    id: digestName.replacingOccurrences(of: ".md", with: ""),
                    file: digestName,
                    pathScope: pathScope,
                    language: "ts",
                    outputRole: "source",
                    contractVersion: metadataStore.enrichmentContractVersion,
                    provenanceHashes: [],
                    generatedAt: generatedAt,
                    confidence: 1.0,
                    freshness: "fresh",
                    tokenCount: 8,
                    sourceMetadataDirectories: sourceMetadataDirectories,
                    fileNamesHash: ContextDigestFolders(projectRoot: tempDir)
                        .fileNamesHash(describedBy: Set(sourceMetadataDirectories + [pathScope]))
                )
            ]
        ).save(projectRoot: tempDir)
    }

    /// Minimal ScanResult equivalent to scanning a project with a single
    /// `src/value.ts` file. Built inline so tests don't depend on the Harn
    /// scanner binary being available. Also persists the matching metadata
    /// store so `ProjectIntakeStatus.capture` reads `readyState=scanned`,
    /// mirroring the side effect the deleted Swift scanner used to perform.
    private func makeFixtureScanResult(projectRoot: String) -> ScanResult {
        let result = makeRawScanResult(projectRoot: projectRoot)
        let store = DirectoryMetadataStore.build(from: result, mergeInto: nil)
        try? store.save(to: projectRoot)
        return result
    }

    private func makeRawScanResult(projectRoot: String) -> ScanResult {
        ScanResult(
            project: ProjectMetadata(
                name: (projectRoot as NSString).lastPathComponent,
                rootPath: projectRoot,
                languages: [LanguageStat(name: "typescript", fileCount: 1, lineCount: 1, percentage: 100.0)],
                totalFiles: 1,
                totalLines: 1,
                lastScannedAt: Date()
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
                    lastModified: Date(),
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
