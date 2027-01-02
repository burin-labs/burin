import XCTest
@testable import BurinCore

final class ContextDigestGeneratorTests: XCTestCase {
    func testSynthesisInputContainsResolvedMetadataAndScannerFileFacts() throws {
        var store = DirectoryMetadataStore()
        var root = DirectoryMetadata()
        root.setNamespace(MetadataNamespace.codebase, ["codePatterns": .list(["root pattern"])])
        var child = DirectoryMetadata()
        child.setNamespace(MetadataNamespace.facts, ["internalModulePaths": .list([.string("api.core")])])
        store.entries["."] = root
        store.entries["packages/api"] = child

        let scanResult = ScanResult(
            project: ProjectMetadata(rootPath: "/tmp/project"),
            folders: [],
            files: [
                FileRecord(
                    id: "f1",
                    relativePath: "packages/api/src/app.py",
                    fileName: "app.py",
                    language: "python"
                )
            ],
            symbols: [],
            dependencies: [],
            repoMap: ""
        )

        let input = try XCTUnwrap(ContextDigestGenerator.synthesisInput(
            metadataStore: store,
            behaviorNotes: ["pytest": ["prefer local fixtures"]],
            scanResult: scanResult
        ).asDict)
        let entries = try XCTUnwrap(input["entries"]?.asList)
        let childEntry = try XCTUnwrap(entries.last?.asDict)
        let namespaces = try XCTUnwrap(
            childEntry["metadata"]?.asDict?["namespaces"]?.asDict
        )

        XCTAssertEqual(
            namespaces[MetadataNamespace.facts]?.asDict?["internalModulePaths"]?.asList,
            [.string("api.core")]
        )
        XCTAssertEqual(
            namespaces[MetadataNamespace.codebase]?.asDict?["codePatterns"]?.asList,
            [.string("root pattern")]
        )
        XCTAssertEqual(
            input["files"]?.asList?.first?.asDict?["extension"],
            .string("py")
        )
        XCTAssertEqual(
            input["behavior_notes"]?.asDict?["pytest"]?.asList,
            [.string("prefer local fixtures")]
        )
    }

    func testHarnRecordsArePersistedWithManifestAndObsoleteFilesRemoved() async throws {
        let root = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let stale = root.appendingPathComponent(".burin/context-digests/stale.md")
        try FileManager.default.createDirectory(
            at: stale.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "stale".write(to: stale, atomically: true, encoding: .utf8)
        try ContextDigestManifest(
            enrichmentContractVersion: DirectoryMetadataStore.currentEnrichmentContractVersion,
            files: ["stale.md"]
        ).save(projectRoot: root.path)

        var store = DirectoryMetadataStore()
        var metadata = DirectoryMetadata()
        metadata.structureHash = "structure-sha"
        metadata.contentHash = "content-sha"
        store.entries["src"] = metadata
        let digest = sourceDigest(id: "source-src", directory: "src")
        let generator = ContextDigestGenerator(
            projectRoot: root.path,
            synthesizer: StubContextDigestSynthesizer(result: .digests([digest]))
        )

        let generated = await generator.generateContextDigests(
            metadataStore: store,
            behaviorNotes: [:],
            scanResult: nil
        )

        XCTAssertEqual(generated.map(\.id), ["source-src"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertEqual(
            try String(
                contentsOf: root.appendingPathComponent(".burin/context-digests/source-src.md"),
                encoding: .utf8
            ),
            digest.body
        )
        let manifest = try XCTUnwrap(ContextDigestManifest.load(projectRoot: root.path))
        XCTAssertEqual(manifest.files, ["source-src.md"])
        XCTAssertEqual(manifest.artifacts.first?.pathScope, "src")
        XCTAssertEqual(manifest.artifacts.first?.outputRole, "source")
        XCTAssertEqual(manifest.artifacts.first?.provenanceHashes, [
            ContextDigestManifest.ProvenanceHash(
                directory: "src",
                structureHash: "structure-sha",
                contentHash: "content-sha"
            )
        ])
    }

    func testUnavailableSynthesisPreservesLastKnownGoodProjection() async throws {
        let root = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let generator = ContextDigestGenerator(
            projectRoot: root.path,
            synthesizer: StubContextDigestSynthesizer(result: .unavailable)
        )
        let existing = root.appendingPathComponent(".burin/context-digests/existing.md")
        try FileManager.default.createDirectory(at: existing.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "last known good".write(to: existing, atomically: true, encoding: .utf8)

        let generated = await generator.generateContextDigests(
            metadataStore: nil,
            behaviorNotes: [:],
            scanResult: nil
        )

        XCTAssertTrue(generated.isEmpty)
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "last known good")
    }

    func testPromotedDigestManifestUsesChildMetadataProvenance() async throws {
        let root = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var store = DirectoryMetadataStore()
        var unit = DirectoryMetadata()
        unit.structureHash = "unit-structure"
        var integration = DirectoryMetadata()
        integration.contentHash = "integration-content"
        store.entries["tests/unit"] = unit
        store.entries["tests/integration"] = integration
        let promoted = ContextDigest(
            id: "tests-tests",
            name: "Create test in tests/unit",
            language: "py",
            taskType: "tests",
            directory: "tests",
            sourceDirectories: ["tests/unit", "tests/integration"],
            body: "# Create test file in tests/\n"
        )
        let generator = ContextDigestGenerator(
            projectRoot: root.path,
            synthesizer: StubContextDigestSynthesizer(result: .digests([promoted]))
        )

        _ = await generator.generateContextDigests(
            metadataStore: store,
            behaviorNotes: [:],
            scanResult: nil
        )

        let manifest = try XCTUnwrap(ContextDigestManifest.load(projectRoot: root.path))
        XCTAssertEqual(manifest.artifacts.first?.sourceMetadataDirectories, [
            "tests/integration",
            "tests/unit"
        ])
        XCTAssertEqual(
            manifest.currentArtifactFiles(for: store, digestNames: manifest.files, projectRoot: root.path),
            manifest.files
        )

        try write("tests/unit/test_new.py", in: root, changed: Date().addingTimeInterval(60))
        XCTAssertEqual(
            manifest.currentArtifactFiles(for: store, digestNames: manifest.files, projectRoot: root.path),
            []
        )
    }

    func testAFileChangedAfterItsSummaryKeepsTheSummaryOutOfTheTurn() async throws {
        let root = try await makeTwoFreshDigestProject()
        defer { try? FileManager.default.removeItem(at: root) }
        func inTurn() -> [String] {
            ContextDigestReminderBuilder.freshDigests(projectRoot: root.path).map(\.artifact.id)
        }
        let later = Date().addingTimeInterval(60)
        XCTAssertEqual(inTurn(), ["source-src", "test-tests"])

        // A page above the folders is not what the summaries are about.
        try write("README.md", in: root, changed: later)
        XCTAssertEqual(inTurn(), ["source-src", "test-tests"])

        try write("src/main.py", in: root, changed: later)
        XCTAssertEqual(inTurn(), ["test-tests"])
        XCTAssertEqual(
            ContextDigestInventory.capture(projectRoot: root.path, metadataStore: nil).freshNames,
            [],
            "without folder facts the lookup trusts all summaries or none"
        )

        // The manifest carries the build facts that every summary repeats.
        try write("pyproject.toml", in: root, changed: later)
        XCTAssertEqual(inTurn(), [])
    }

    func testOnlyVisibleFilesComingOrGoingHideASummary() async throws {
        let root = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let earlier = Date().addingTimeInterval(-60)
        try write("src/main.py", in: root, changed: earlier)
        try write("src/helper.py", in: root, changed: earlier)
        let generator = ContextDigestGenerator(
            projectRoot: root.path,
            synthesizer: StubContextDigestSynthesizer(
                result: .digests([sourceDigest(id: "source-src", directory: "src")])
            )
        )
        _ = await generator.generateContextDigests(metadataStore: nil, behaviorNotes: [:], scanResult: nil)
        func isInTurn() -> Bool {
            !ContextDigestReminderBuilder.freshDigests(projectRoot: root.path).isEmpty
        }

        // Finder and a test run change the folder's date without an edit.
        let later = Date().addingTimeInterval(60)
        let source = root.appendingPathComponent("src")
        try write("src/.DS_Store", in: root, changed: later)
        try FileManager.default.createDirectory(
            at: source.appendingPathComponent("__pycache__"),
            withIntermediateDirectories: true
        )
        try write("src/__pycache__/main.pyc", in: root, changed: later)
        try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: source.path)
        XCTAssertTrue(isInTurn())

        // A moved file keeps its own old date.
        let helper = source.appendingPathComponent("helper.py")
        let renamed = source.appendingPathComponent("renamed.py")
        try FileManager.default.moveItem(at: helper, to: renamed)
        XCTAssertFalse(isInTurn())
        try FileManager.default.moveItem(at: renamed, to: helper)
        XCTAssertTrue(isInTurn())

        try FileManager.default.removeItem(at: helper)
        XCTAssertFalse(isInTurn())
    }

    func testOneLookupReadsAFolderOnce() throws {
        let root = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folders = ContextDigestFolders(projectRoot: root.path)
        XCTAssertEqual(folders.files(in: "src")?.map(\.name), [])
        try write("src/main.py", in: root, changed: Date())

        XCTAssertEqual(folders.files(in: "src")?.map(\.name), [], "the second question is answered from memory")
        XCTAssertEqual(ContextDigestFolders(projectRoot: root.path).files(in: "src")?.map(\.name), ["main.py"])
    }

    func testASummaryIsAsOldAsTheScanItWasBuiltFrom() async throws {
        let root = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("src/main.py", in: root, changed: Date().addingTimeInterval(-30))
        let digest = sourceDigest(id: "source-src", directory: "src")
        let generator = ContextDigestGenerator(
            projectRoot: root.path,
            synthesizer: StubContextDigestSynthesizer(result: .digests([digest]))
        )
        var scan = ScanResult.empty(projectRoot: root.path)
        scan.project.lastScannedAt = Date().addingTimeInterval(-60)

        _ = await generator.generateContextDigests(metadataStore: nil, behaviorNotes: [:], scanResult: scan)

        XCTAssertTrue(ContextDigestReminderBuilder.freshDigests(projectRoot: root.path).isEmpty)
    }

    func testGeneratedDigestBuildsTypedContextArtifactReminder() async throws {
        let root = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let digest = sourceDigest(id: "source-src", directory: "src")
        let generator = ContextDigestGenerator(
            projectRoot: root.path,
            synthesizer: StubContextDigestSynthesizer(result: .digests([digest]))
        )
        _ = await generator.generateContextDigests(
            metadataStore: nil,
            behaviorNotes: [:],
            scanResult: nil
        )

        let reminder = try XCTUnwrap(
            ContextDigestReminderBuilder.remindersForCurrentDigests(projectRoot: root.path).first
        )
        XCTAssertEqual(reminder.roleHint, .system)
        XCTAssertEqual(reminder.tags, ["context_digest", "source"])
        let data = try XCTUnwrap(reminder.body.data(using: .utf8))
        let artifact = try JSONDecoder().decode(HarnContextArtifact.self, from: data)
        XCTAssertEqual(artifact.id, "source-src")
        XCTAssertEqual(artifact.scope.path, "src")
        XCTAssertEqual(artifact.body, digest.body)
    }

    func testProductionAdapterNamesHarnOwnedPipeline() {
        XCTAssertEqual(
            HarnContextDigestSynthesizer.pipelineName,
            "infra/context-digest-synthesis"
        )
    }

    func testBudgetedRemindersForFittingSetMatchesPushAll() async throws {
        let root = try await makeTwoFreshDigestProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let pushAll = ContextDigestReminderBuilder.remindersForCurrentDigests(projectRoot: root.path)
        let allIds = ContextDigestReminderBuilder.freshDigests(projectRoot: root.path).map(\.artifact.id)

        let budgeted = await ContextDigestReminderBuilder.budgetedReminders(
            projectRoot: root.path
        ) { _ in
            let keptIds = allIds.map { "\"\($0)\"" }.joined(separator: ",")
            return "{\"variant\":\"budget\",\"kept_ids\":[\(keptIds)],\"total_tokens\":70,\"dropped\":0}"
        }

        XCTAssertEqual(budgeted.map(\.dedupeKey), pushAll.map(\.dedupeKey))
        XCTAssertEqual(budgeted.map(\.body), pushAll.map(\.body))
    }

    func testBudgetedRemindersDropsCappedDigest() async throws {
        let root = try await makeTwoFreshDigestProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let keptId = try XCTUnwrap(
            ContextDigestReminderBuilder.freshDigests(projectRoot: root.path).first?.artifact.id
        )
        let budgeted = await ContextDigestReminderBuilder.budgetedReminders(
            projectRoot: root.path
        ) { _ in
            "{\"variant\":\"budget\",\"kept_ids\":[\"\(keptId)\"],\"total_tokens\":40,\"dropped\":1}"
        }
        XCTAssertEqual(budgeted.map(\.dedupeKey), ["context_digest/\(keptId)"])
    }

    func testBudgetedRemindersOffInjectsNothing() async throws {
        let root = try await makeTwoFreshDigestProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let budgeted = await ContextDigestReminderBuilder.budgetedReminders(
            projectRoot: root.path
        ) { _ in
            "{\"variant\":\"off\",\"kept_ids\":[],\"total_tokens\":0,\"dropped\":2}"
        }
        XCTAssertTrue(budgeted.isEmpty)
    }

    func testBudgetedRemindersFallsBackToPushAllOnPipelineFailure() async throws {
        let root = try await makeTwoFreshDigestProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let pushAll = ContextDigestReminderBuilder.remindersForCurrentDigests(projectRoot: root.path)
        let budgeted = await ContextDigestReminderBuilder.budgetedReminders(
            projectRoot: root.path
        ) { _ in nil }
        XCTAssertEqual(budgeted.map(\.dedupeKey), pushAll.map(\.dedupeKey))
    }

    func testBudgetedRemindersEmptyProjectInjectsNothing() async throws {
        let root = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var pipelineInvoked = false
        let budgeted = await ContextDigestReminderBuilder.budgetedReminders(
            projectRoot: root.path
        ) { _ in
            pipelineInvoked = true
            return "{\"variant\":\"budget\",\"kept_ids\":[],\"total_tokens\":0,\"dropped\":0}"
        }
        XCTAssertTrue(budgeted.isEmpty)
        XCTAssertFalse(pipelineInvoked)
    }

    private func makeTwoFreshDigestProject() async throws -> URL {
        let root = try makeProjectRoot()
        let digests = [
            sourceDigest(id: "source-src", directory: "src"),
            ContextDigest(
                id: "test-tests",
                name: "Create test in tests",
                language: "py",
                taskType: "tests",
                directory: "tests",
                body: "# Create test file in tests/\n"
            )
        ]
        let generator = ContextDigestGenerator(
            projectRoot: root.path,
            synthesizer: StubContextDigestSynthesizer(result: .digests(digests))
        )
        _ = await generator.generateContextDigests(
            metadataStore: nil,
            behaviorNotes: [:],
            scanResult: nil
        )
        return root
    }

    private func sourceDigest(id: String, directory: String) -> ContextDigest {
        ContextDigest(
            id: id,
            name: "Working in \(directory)",
            language: "py",
            taskType: "feature",
            directory: directory,
            body: "# Working in \(directory)/\n\n## Purpose: main application\n"
        )
    }

    private func makeProjectRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "context-digest-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        for folder in ["src", "tests/unit", "tests/integration"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(folder),
                withIntermediateDirectories: true
            )
        }
        return root
    }

    private func write(_ path: String, in root: URL, changed: Date) throws {
        let file = root.appendingPathComponent(path)
        try "changed\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: changed], ofItemAtPath: file.path)
    }
}

private struct StubContextDigestSynthesizer: ContextDigestSynthesizing {
    let result: ContextDigestSynthesisResult

    func synthesize(
        projectRoot: String,
        input: HarnValue,
        scanResult: ScanResult?
    ) async -> ContextDigestSynthesisResult {
        result
    }
}
