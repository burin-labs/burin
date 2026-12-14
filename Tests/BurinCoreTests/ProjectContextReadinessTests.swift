import XCTest
@testable import BurinCore

final class ProjectContextReadinessTests: XCTestCase {
    private var projectRoot: String!
    private var homeRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("burin-context-readiness-test-\(UUID().uuidString)", isDirectory: true)
        projectRoot = base.appendingPathComponent("workspace", isDirectory: true).path
        homeRoot = base.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: homeRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let projectRoot {
            try? FileManager.default.removeItem(atPath: (projectRoot as NSString).deletingLastPathComponent)
        }
        projectRoot = nil
        homeRoot = nil
        super.tearDown()
    }

    func testCaptureSummarizesReadyArtifactsAndProvenance() throws {
        try makeSourceFixture()
        let scanResult = makeScanResult(projectRoot: projectRoot)
        var store = DirectoryMetadataStore.build(from: scanResult, mergeInto: nil)
        var root = store.entries[""] ?? DirectoryMetadata()
        root.set(MetadataNamespace.classification, "readyState", .string("skilled"))
        root.set(
            MetadataNamespace.classification,
            "enrichmentContractVersion",
            .int(DirectoryMetadataStore.currentEnrichmentContractVersion)
        )
        var src = store.entries["src"] ?? DirectoryMetadata()
        src.structureHash = "src-structure"
        src.contentHash = "src-content"
        store.entries[""] = root
        store.entries["src"] = src
        try store.save(to: projectRoot)
        try writeContextDigest(name: "typescript.md", body: "# TypeScript conventions\nUse parametrized tests.\n")
        try writeContextDigestManifest(name: "typescript.md", metadataStore: store)
        try writeTemplate()
        let memory = try JSONDecoder().decode(ProjectMemory.self, from: Data("""
        {"id": "table-memory", "scope": "project", "status": "accepted",
         "text": "Prefer table-driven tests for formatter edge cases."}
        """.utf8))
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

        let readiness = ProjectContextReadiness.capture(
            projectRoot: projectRoot,
            scanResult: scanResult,
            metadataStore: store,
            memories: ProjectMemoryListing(memories: [memory]),
            now: Date(timeIntervalSince1970: 2_000)
        )

        XCTAssertTrue(readiness.ready)
        XCTAssertEqual(readiness.executionReadiness, "ready")
        XCTAssertTrue(readiness.gaps.isEmpty, "Unexpected gaps: \(readiness.gaps)")
        XCTAssertEqual(readiness.componentState("deterministic_scan"), "ready")
        XCTAssertEqual(readiness.componentState("llm_enrichment"), "skilled")
        XCTAssertEqual(readiness.componentState("context_digests"), "ready")
        XCTAssertEqual(readiness.componentState("templates"), "ready")
        XCTAssertEqual(readiness.componentState("memories"), "ready")
        XCTAssertEqual(readiness.componentState("prompt_librarian"), "ready")
        XCTAssertEqual(readiness.contextDigestDrift.driftCount, 0)
        XCTAssertTrue(readiness.traceArtifacts.contains { $0.id == "digest:typescript" })
        XCTAssertTrue(readiness.traceArtifacts.contains { $0.id == "template:ts-test" })
        XCTAssertTrue(readiness.traceArtifacts.contains { $0.id == "memory:\(memory.id)" })
        XCTAssertTrue(readiness.traceArtifacts.contains { $0.id == "librarian:table-tests" })
        XCTAssertTrue(readiness.oneLineSummary.contains("Context ready"))
        XCTAssertEqual(readiness.personSummary, "Burin knows this project.")
        XCTAssertTrue(readiness.renderCompactText().contains("Loaded context artifacts:"))
    }

    func testUnavailableScanCannotRenderAsComplete() {
        let readiness = ProjectContextReadiness.capture(
            projectRoot: projectRoot,
            scanResult: .empty(projectRoot: projectRoot)
        )

        XCTAssertEqual(readiness.componentState("deterministic_scan"), "missing")
        XCTAssertFalse(readiness.ready)
        XCTAssertFalse(readiness.intake.hasScanResult)
        XCTAssertEqual(readiness.intake.scanCoverage, .unavailable)
        XCTAssertEqual(readiness.intakeStatusACP()["scan_coverage"]?.stringValue, "unavailable")
        XCTAssertTrue(readiness.gaps.contains { $0.contains("scanner unavailable") })
    }

    /// The "How the agent worked" panel showed the agent's key=value line
    /// ("Context blocked: scan=no, metadata=scanned, digests=0, ...").
    func testUnscannedProjectReadsPlainlyToAPersonAndKeepsTheAgentLine() {
        let readiness = ProjectContextReadiness.capture(
            projectRoot: projectRoot,
            scanResult: .empty(projectRoot: projectRoot)
        )

        XCTAssertEqual(readiness.personStateLabel, "Incomplete")
        XCTAssertEqual(readiness.personSummary, "Burin hasn't finished reading this project yet.")
        XCTAssertEqual(readiness.personArtifacts.first?.title, "Scan result")
        XCTAssertEqual(readiness.personArtifacts.first?.personFreshness, "Missing")
        XCTAssertTrue(readiness.oneLineSummary.hasPrefix("Context blocked: scan=no"))
    }

    func testFileLimitedScanKeepsEvidenceButDoesNotClaimCompleteCoverage() throws {
        var scanResult = makeScanResult(projectRoot: projectRoot)
        scanResult.scanCoverage = .fileLimit
        let cached = try JSONDecoder().decode(ScanResult.self, from: JSONEncoder().encode(scanResult))
        let readiness = ProjectContextReadiness.capture(
            projectRoot: projectRoot,
            scanResult: cached
        )

        XCTAssertEqual(cached.scanCoverage, .fileLimit)
        XCTAssertEqual(readiness.componentState("deterministic_scan"), "partial")
        XCTAssertEqual(readiness.intake.fileCount, 1)
        XCTAssertTrue(readiness.intake.hasScanResult)
        XCTAssertEqual(readiness.intakeStatusACP()["scan_coverage"]?.stringValue, "file_limit")
        XCTAssertFalse(readiness.ready)
        XCTAssertTrue(readiness.gaps.contains { $0.contains("unscanned files") })

        let incompleteMetadata = DirectoryMetadataStore.build(from: cached, mergeInto: nil)
        let intake = ProjectIntakeStatus.capture(
            projectRoot: projectRoot,
            scanResult: cached,
            metadataStore: incompleteMetadata
        )
        XCTAssertGreaterThan(intake.metadataEntryCount, 0)
        XCTAssertEqual(intake.executionReadiness, "blocked", "partial scan cannot hide missing enrichment")
    }

    func testFailedRefreshKeepsCachedEvidenceButReportsStaleCoverage() {
        var scanResult = makeScanResult(projectRoot: projectRoot)
        scanResult.scanCoverage = .stale
        let readiness = ProjectContextReadiness.capture(
            projectRoot: projectRoot,
            scanResult: scanResult
        )

        XCTAssertEqual(readiness.componentState("deterministic_scan"), "partial")
        XCTAssertEqual(readiness.intake.fileCount, 1)
        XCTAssertTrue(readiness.intake.hasScanResult)
        XCTAssertFalse(readiness.ready)
        XCTAssertEqual(readiness.intakeStatusACP()["scan_coverage"]?.stringValue, "stale")
        XCTAssertTrue(readiness.gaps.contains { $0.contains("new or changed files are unverified") })
    }

    func testLegacyScanCacheHasUnknownCoverageRatherThanComplete() throws {
        let scanResult = makeScanResult(projectRoot: projectRoot)
        let encoded = try JSONEncoder().encode(scanResult)
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        payload.removeValue(forKey: "scanCoverage")
        let legacy = try JSONDecoder().decode(
            ScanResult.self,
            from: JSONSerialization.data(withJSONObject: payload)
        )
        let readiness = ProjectContextReadiness.capture(
            projectRoot: projectRoot,
            scanResult: legacy
        )

        XCTAssertNil(legacy.scanCoverage)
        XCTAssertEqual(readiness.componentState("deterministic_scan"), "partial")
        XCTAssertTrue(readiness.gaps.contains { $0.contains("coverage is unknown") })
    }

    func testCaptureReportsEnrichmentGapsAndDisabledAutoEnrichment() throws {
        try makeSourceFixture()
        let scanResult = makeScanResult(projectRoot: projectRoot)
        var store = DirectoryMetadataStore.build(from: scanResult, mergeInto: nil)
        var root = store.entries[""] ?? DirectoryMetadata()
        root.set(MetadataNamespace.classification, "readyState", .string("ready_with_gaps"))
        root.set(
            MetadataNamespace.classification,
            "enrichmentContractVersion",
            .int(DirectoryMetadataStore.currentEnrichmentContractVersion)
        )
        root.set(MetadataNamespace.classification, "enrichmentFailureCount", .int(1))
        root.set(MetadataNamespace.classification, "enrichmentFailureDirs", .list([.string("src")]))
        store.entries[""] = root
        try store.save(to: projectRoot)

        let readiness = ProjectContextReadiness.capture(
            projectRoot: projectRoot,
            scanResult: scanResult,
            metadataStore: store,
            now: Date(timeIntervalSince1970: 3_000)
        )

        XCTAssertFalse(readiness.ready)
        XCTAssertEqual(readiness.executionReadiness, "ready_with_gaps")
        XCTAssertTrue(readiness.gaps.contains { $0.contains("Retry 1 enrichment gap") })
        XCTAssertTrue(readiness.renderCompactText().contains("/context retry"))
    }

    func testCaptureReportsStaleGeneratedDigestsFromManifest() throws {
        try makeSourceFixture()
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

        let digestName = "typescript.md"
        try writeContextDigest(name: digestName, body: "# TypeScript conventions\n")
        try ContextDigestManifest(
            metadataGeneratedAt: Date(timeIntervalSince1970: 1_000),
            enrichmentContractVersion: DirectoryMetadataStore.currentEnrichmentContractVersion,
            files: [digestName]
        ).save(projectRoot: projectRoot)
        try writeTemplate()

        let readiness = ProjectContextReadiness.capture(
            projectRoot: projectRoot,
            scanResult: scanResult
        )

        XCTAssertFalse(readiness.ready)
        XCTAssertEqual(readiness.componentState("context_digests"), "stale")
        XCTAssertTrue(readiness.staleComponents.contains("Directory context"))
        XCTAssertTrue(readiness.gaps.contains { $0.contains("Refresh 1 context digest") })
        XCTAssertTrue(
            readiness.traceArtifacts.contains { $0.id == "digest:typescript" && $0.freshness == "stale" }
        )
    }

    func testCaptureReportsCodeAnchoredDirectoryContextDrift() throws {
        try makeSourceFixture()
        let scanResult = makeScanResult(projectRoot: projectRoot)
        var store = DirectoryMetadataStore.build(from: scanResult, mergeInto: nil)
        var root = store.entries[""] ?? DirectoryMetadata()
        root.set(MetadataNamespace.classification, "readyState", .string("skilled"))
        root.set(
            MetadataNamespace.classification,
            "enrichmentContractVersion",
            .int(DirectoryMetadataStore.currentEnrichmentContractVersion)
        )
        var src = store.entries["src"] ?? DirectoryMetadata()
        src.structureHash = "current-structure"
        src.contentHash = "current-content"
        store.entries[""] = root
        store.entries["src"] = src
        try store.save(to: projectRoot)

        let digestName = "typescript.md"
        try writeContextDigest(name: digestName, body: "# TypeScript conventions\n")
        try ContextDigestManifest(
            metadataGeneratedAt: store.generatedAt,
            enrichmentContractVersion: store.enrichmentContractVersion,
            files: [digestName],
            artifacts: [
                ContextDigestManifest.Artifact(
                    id: "typescript",
                    file: digestName,
                    pathScope: "src",
                    language: "ts",
                    outputRole: "source",
                    contractVersion: store.enrichmentContractVersion,
                    provenanceHashes: [
                        ContextDigestManifest.ProvenanceHash(
                            directory: "src",
                            structureHash: "current-structure",
                            contentHash: "old-content"
                        )
                    ],
                    generatedAt: Date(timeIntervalSince1970: 2_000),
                    confidence: 1.0,
                    freshness: "fresh",
                    tokenCount: 8,
                    sourceMetadataDirectories: ["src"]
                )
            ]
        ).save(projectRoot: projectRoot)
        try writeTemplate()

        let readiness = ProjectContextReadiness.capture(
            projectRoot: projectRoot,
            scanResult: scanResult,
            metadataStore: store
        )

        XCTAssertFalse(readiness.ready)
        XCTAssertEqual(readiness.contextDigestDrift.driftCount, 1)
        XCTAssertEqual(readiness.contextDigestDrift.staleCount, 1)
        XCTAssertEqual(readiness.contextDigestDrift.unverifiedCount, 0)
        XCTAssertEqual(readiness.componentState("context_digests"), "stale")
        XCTAssertTrue(readiness.staleComponents.contains("Directory context"))
        XCTAssertTrue(readiness.gaps.contains { $0.contains("Review 1 stale or unverified directory-context claim") })
        XCTAssertTrue(readiness.oneLineSummary.contains("drift=1"))
        XCTAssertTrue(readiness.renderCompactText().contains("Directory context drift: 1"))
        XCTAssertEqual(readiness.intakeStatusACP()["context_digest_drift_count"]?.intValue, 1)
    }

    func testDriftInventoryReportsUnverifiedProvenanceAnchors() throws {
        var store = DirectoryMetadataStore()
        var src = DirectoryMetadata()
        src.structureHash = "current-structure"
        src.contentHash = "current-content"
        store.entries["src"] = src

        let manifest = ContextDigestManifest(
            metadataGeneratedAt: store.generatedAt,
            enrichmentContractVersion: store.enrichmentContractVersion,
            files: ["typescript.md"],
            artifacts: [
                ContextDigestManifest.Artifact(
                    id: "typescript",
                    file: "typescript.md",
                    pathScope: "src",
                    language: "ts",
                    outputRole: "source",
                    contractVersion: store.enrichmentContractVersion,
                    provenanceHashes: [],
                    generatedAt: Date(timeIntervalSince1970: 2_000),
                    confidence: 1.0,
                    freshness: "fresh",
                    tokenCount: 8,
                    sourceMetadataDirectories: ["src"]
                )
            ]
        )

        let inventory = ContextDigestDriftInventory.capture(manifest: manifest, metadataStore: store)

        XCTAssertEqual(inventory.driftCount, 1)
        XCTAssertEqual(inventory.staleCount, 0)
        XCTAssertEqual(inventory.unverifiedCount, 1)
        XCTAssertEqual(inventory.records.first?.state, "unverified")
        XCTAssertEqual(inventory.records.first?.directory, "src")
    }

    func testDirectoryContextReviewStorePersistsDispositionAndOptOut() throws {
        let store = DirectoryContextReviewStore(projectRoot: projectRoot)
        let acceptedAt = Date(timeIntervalSince1970: 10)
        let optedOutAt = Date(timeIntervalSince1970: 20)

        _ = try store.mark(
            id: "typescript:0:src",
            disposition: "accepted",
            now: acceptedAt
        )
        _ = try store.setOptedOut(
            id: "typescript:0:src",
            optedOut: true,
            now: optedOutAt
        )

        let record = store.load().record(for: "typescript:0:src")
        XCTAssertEqual(record.disposition, "accepted")
        XCTAssertTrue(record.optedOut)
        XCTAssertEqual(record.updatedAt, optedOutAt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.path))
    }

    private func makeSourceFixture() throws {
        let src = (projectRoot as NSString).appendingPathComponent("src")
        try FileManager.default.createDirectory(atPath: src, withIntermediateDirectories: true)
        try "export const value = 1\n".write(
            toFile: (src as NSString).appendingPathComponent("value.ts"),
            atomically: true,
            encoding: .utf8
        )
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
        let generatedAt = Date(timeIntervalSince1970: 2_000)
        let sourceMetadataDirectories = metadataStore.entries["src"] == nil ? ["."] : ["src"]
        try ContextDigestManifest(
            generatedAt: generatedAt,
            metadataGeneratedAt: metadataStore.generatedAt,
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
                    provenanceHashes: sourceMetadataDirectories.map { directory in
                        let metadata = metadataEntry(directory, metadataStore: metadataStore)
                        return ContextDigestManifest.ProvenanceHash(
                            directory: directory,
                            structureHash: metadata?.structureHash,
                            contentHash: metadata?.contentHash
                        )
                    },
                    generatedAt: generatedAt,
                    confidence: 1.0,
                    freshness: "fresh",
                    tokenCount: 8,
                    sourceMetadataDirectories: sourceMetadataDirectories
                )
            ]
        ).save(projectRoot: projectRoot)
    }

    private func metadataEntry(
        _ directory: String,
        metadataStore: DirectoryMetadataStore
    ) -> DirectoryMetadata? {
        if directory == "." {
            return metadataStore.entries[""] ?? metadataStore.entries["."]
        }
        return metadataStore.entries[directory]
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

private extension ProjectContextReadiness {
    func componentState(_ id: String) -> String? {
        components.first { $0.id == id }?.state
    }
}
