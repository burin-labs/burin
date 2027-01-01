import AcceptanceSupport
import XCTest
@testable import BurinApp
import BurinCore

@MainActor
final class RepoScannerTests: XCTestCase {
    private var tempDir: String?

    private enum PublishedScanResultWaitError: Error {
        case streamEnded
        case timedOut
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.removeItem(atPath: tempDir)
        }
        try await super.tearDown()
    }

    private func publishedScanResult(from scanner: RepoScanner, timeout: TimeInterval) async throws -> ScanResult {
        // Poll the @Published `scanResult` until it lands or the deadline
        // passes. (A `withThrowingTaskGroup` + `$scanResult.values` wait trips
        // a region-based-isolation-checker compiler bug on this toolchain.)
        let deadline = ContinuousClock.now.advanced(by: .seconds(max(timeout, 0)))
        repeat {
            if let result = scanner.scanResult {
                return result
            }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        if let result = scanner.scanResult {
            return result
        }
        throw PublishedScanResultWaitError.timedOut
    }

    // MARK: - ScanProgress Tests

    func testScanProgressOverallProgressAtStart() {
        let progress = ScanProgress()
        XCTAssertEqual(progress.overallProgress, 0, accuracy: 0.01)
    }

    func testScanProgressOverallProgressMidPhase() {
        var progress = ScanProgress()
        progress.phase = .symbolExtraction
        progress.phaseProgress = 0.5

        // symbolExtraction is index 1 of 7 phases
        // base = 1/7, plus 0.5 * (1/7)
        let phases = ScanPhase.allCases
        let expected = Double(1) / Double(phases.count) + 0.5 / Double(phases.count)
        XCTAssertEqual(progress.overallProgress, expected, accuracy: 0.01)
    }

    func testScanProgressOverallProgressAtComplete() {
        var progress = ScanProgress()
        progress.phase = .complete
        progress.phaseProgress = 0 // phaseProgress resets, but index is at the end

        // .complete is the last phase (index 6 of 7)
        let phases = ScanPhase.allCases
        let expected = Double(phases.count - 1) / Double(phases.count)
        XCTAssertEqual(progress.overallProgress, expected, accuracy: 0.01)
    }

    func testScanProgressOverallProgressMonotonicallyIncreases() {
        let phases = ScanPhase.allCases
        var lastProgress = -1.0

        for phase in phases {
            var progress = ScanProgress()
            progress.phase = phase
            progress.phaseProgress = 0.5
            let overall = progress.overallProgress
            XCTAssertGreaterThan(overall, lastProgress,
                                "Progress should increase from phase to phase; got \(overall) after \(lastProgress) at \(phase)")
            lastProgress = overall
        }
    }

    // MARK: - Display Message Tests

    func testDisplayMessageFileDiscovery() {
        var progress = ScanProgress()
        progress.phase = .fileDiscovery
        progress.filesDiscovered = 42
        XCTAssertTrue(progress.displayMessage.contains("42"))
        XCTAssertTrue(progress.displayMessage.contains("Discovering"))
    }

    func testDisplayMessageSymbolExtraction() {
        var progress = ScanProgress()
        progress.phase = .symbolExtraction
        progress.filesDiscovered = 100
        progress.filesProcessed = 50
        progress.symbolsFound = 300
        let msg = progress.displayMessage
        XCTAssertTrue(msg.contains("50/100"), "Should show files processed/total: \(msg)")
        XCTAssertTrue(msg.contains("300"), "Should show symbol count: \(msg)")
    }

    func testDisplayMessageDependencyGraph() {
        var progress = ScanProgress()
        progress.phase = .dependencyGraph
        XCTAssertTrue(progress.displayMessage.contains("dependency"))
    }

    func testDisplayMessageGitHistory() {
        var progress = ScanProgress()
        progress.phase = .gitHistory
        XCTAssertTrue(progress.displayMessage.contains("git"))
    }

    func testDisplayMessageImportanceScoring() {
        var progress = ScanProgress()
        progress.phase = .importanceScoring
        XCTAssertTrue(progress.displayMessage.contains("importance"))
    }

    func testDisplayMessageRepoMap() {
        var progress = ScanProgress()
        progress.phase = .repoMap
        XCTAssertTrue(progress.displayMessage.contains("repo map"))
    }

    func testDisplayMessageComplete() {
        var progress = ScanProgress()
        progress.phase = .complete
        progress.filesDiscovered = 120
        progress.symbolsFound = 450
        let msg = progress.displayMessage
        XCTAssertTrue(msg.contains("120"), "Should show file count: \(msg)")
        XCTAssertTrue(msg.contains("450"), "Should show symbol count: \(msg)")
        XCTAssertTrue(msg.contains("indexed"), "Should indicate completion: \(msg)")
    }

    // MARK: - ScanPhase Tests

    func testScanPhaseRawValuesAreHumanReadable() {
        for phase in ScanPhase.allCases {
            XCTAssertFalse(phase.rawValue.isEmpty)
            // Raw values should be capitalized first word (human-readable)
            let first = phase.rawValue.first!
            XCTAssertTrue(first.isUppercase || first.isLetter,
                          "Phase raw value should start with a letter: \(phase.rawValue)")
        }
    }

    // MARK: - SymbolKindRS Tests

    func testTypeDefinitionKinds() {
        let typeKinds: [SymbolKindRS] = [.classDecl, .structDecl, .enumDecl, .protocolDecl, .interfaceDecl]
        for kind in typeKinds {
            XCTAssertTrue(kind.isTypeDefinition, "\(kind) should be a type definition")
        }
    }

    func testNonTypeDefinitionKinds() {
        let nonTypeKinds: [SymbolKindRS] = [.function, .method, .typeAlias, .property, .variable, .constant, .module, .other]
        for kind in nonTypeKinds {
            XCTAssertFalse(kind.isTypeDefinition, "\(kind) should NOT be a type definition")
        }
    }

    // MARK: - ScanResult Tests

    func testScanResultCodableRoundTrip() throws {
        let result = ScanResult(
            project: ProjectMetadata(
                name: "TestProject",
                rootPath: "/tmp/test",
                languages: [LanguageStat(name: "swift", fileCount: 10, lineCount: 500, percentage: 100)],
                totalFiles: 10,
                totalLines: 500,
                lastScannedAt: Date()
            ),
            folders: [
                FolderRecord(id: "Sources", relativePath: "Sources", fileCount: 10, lineCount: 500, dominantLanguage: "swift")
            ],
            files: [
                FileRecord(
                    id: "Sources/main.swift",
                    relativePath: "Sources/main.swift",
                    fileName: "main.swift",
                    language: "swift",
                    lineCount: 50,
                    sizeBytes: 1200
                )
            ],
            symbols: [
                SymbolRecord(
                    id: "Sources/main.swift:App:1",
                    name: "App",
                    kind: .structDecl,
                    filePath: "Sources/main.swift",
                    line: 1,
                    signature: "struct App",
                    referenceCount: 3,
                    importanceScore: 8.0
                )
            ],
            dependencies: [
                DependencyEdge(fromFile: "Sources/main.swift", toModule: "Foundation")
            ],
            repoMap: "Sources/main.swift:\n  struct App"
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(result)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(ScanResult.self, from: data)

        XCTAssertEqual(decoded.project.name, "TestProject")
        XCTAssertEqual(decoded.files.count, 1)
        XCTAssertEqual(decoded.symbols.count, 1)
        XCTAssertEqual(decoded.symbols[0].name, "App")
        XCTAssertEqual(decoded.symbols[0].kind, .structDecl)
        XCTAssertEqual(decoded.symbols[0].importanceScore, 8.0)
        XCTAssertEqual(decoded.dependencies.count, 1)
        XCTAssertEqual(decoded.repoMap, "Sources/main.swift:\n  struct App")
    }

    @MainActor
    func testInvalidSavedScanIsIgnored() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("BurinRepoScannerTests-\(UUID().uuidString)")
        tempDir = root
        let indexDir = (root as NSString).appendingPathComponent(".burin/index")
        try FileManager.default.createDirectory(atPath: indexDir, withIntermediateDirectories: true)
        let cachedPath = (indexDir as NSString).appendingPathComponent("scan-result.json")
        try "{ invalid json }".write(toFile: cachedPath, atomically: true, encoding: .utf8)

        let scanner = RepoScanner(mayScan: { _ in true })
        scanner.configure(projectRoot: root)

        let result = await scanner.resultAfterLoadingCache()
        XCTAssertNil(result)
    }

    @MainActor
    func testScanUsesHarnScannerOutput() async throws {
        // Cold-starts a harn scanner child; gated to the non-required
        // integration lane so an environmental subprocess crash can't SIGBUS
        // the whole required `swift test` run.
        _ = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")

        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("BurinRepoScannerTests-\(UUID().uuidString)")
        tempDir = root
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try "const std = @import(\"std\");\n\npub fn main() void {}\n".write(
            toFile: (root as NSString).appendingPathComponent("main.zig"),
            atomically: true,
            encoding: .utf8
        )

        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root)
        defer { WorkspaceTrustStore.shared.forget(projectRoot: root) }
        let scanner = RepoScanner(startupScanDelayNanoseconds: 0)
        scanner.configure(projectRoot: root)

        // Subscribe before triggering scan() so the change event cannot land
        // between scan() and the await.
        //
        // Use a wider budget on CI (300 s) to absorb Harn subprocess cold-start
        // latency on heavily-loaded GitHub Actions macOS runners, while keeping
        // a tighter local timeout (60 s) that still catches genuine hangs.
        let scanTimeout: TimeInterval = ProcessInfo.processInfo.environment["CI"] == "true" ? 300 : 60
        let resultTask = Task { try await publishedScanResult(from: scanner, timeout: scanTimeout) }
        scanner.scan()

        let result = try await resultTask.value
        XCTAssertTrue(result.files.contains(where: { $0.relativePath == "main.zig" }))
    }

    @MainActor
    func testScanPublishesEmptyResultWhenHarnScannerUnavailable() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("BurinRepoScannerTests-\(UUID().uuidString)")
        tempDir = root
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)

        let scanner = RepoScanner(
            startupScanDelayNanoseconds: 0,
            scanProvider: { _, onProgress in
                onProgress(ScanProgress())
                return nil
            },
            mayScan: { _ in true }
        )
        scanner.configure(projectRoot: root)

        let resultTask = Task { try await publishedScanResult(from: scanner, timeout: 2) }
        scanner.scan()

        let result = try await resultTask.value
        XCTAssertEqual(
            (result.project.rootPath as NSString).standardizingPath,
            (root as NSString).standardizingPath
        )
        XCTAssertTrue(result.files.isEmpty)
        XCTAssertEqual(result.scanCoverage, .unavailable)
        XCTAssertFalse(scanner.isScanning)
    }

    /// The first project's saved scan finishes loading after the window has
    /// moved to a second project. It must not land there.
    @MainActor
    func testSavedScanOfAProjectThatWasLeftIsDiscarded() async {
        let gate = DispatchSemaphore(value: 0)
        let scanner = RepoScanner(cacheLoader: { root in
            XCTAssertFalse(Thread.isMainThread)
            guard root == "/first" else { return nil }
            gate.wait()
            return ScanResult.empty(projectRoot: root)
        })
        scanner.configure(projectRoot: "/first")
        let first = Task { await scanner.resultAfterLoadingCache() }
        await Task.yield()
        scanner.configure(projectRoot: "/second")
        gate.signal()
        _ = await first.value
        let second = await scanner.resultAfterLoadingCache()
        XCTAssertNil(second)

        gate.signal()
        scanner.configure(projectRoot: "/first")
        let returned = await scanner.resultAfterLoadingCache()
        XCTAssertNotNil(returned)
    }

    @MainActor
    func testFailedRefreshKeepsCachedFilesAfterTreeChanges() async throws {
        let root = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("BurinRepoScannerTests-\(UUID().uuidString)")
        tempDir = root
        let indexDir = (root as NSString).appendingPathComponent(".burin/index")
        try FileManager.default.createDirectory(atPath: indexDir, withIntermediateDirectories: true)
        try "let value = 1\n".write(
            toFile: (root as NSString).appendingPathComponent("main.swift"),
            atomically: true,
            encoding: .utf8
        )
        let cached = ScanResult(
            project: ProjectMetadata(name: "Cached", rootPath: root, totalFiles: 1, lastScannedAt: Date()),
            folders: [],
            files: [FileRecord(id: "main.swift", relativePath: "main.swift", fileName: "main.swift", language: "swift")],
            symbols: [],
            dependencies: [],
            repoMap: ""
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        // Records the path rules, as every real save does. Without them the scan counts as outdated.
        try DirectoryMetadataStore().save(to: root)
        try encoder.encode(cached).write(to: URL(fileURLWithPath: ScanResultCache.persistedPath(projectRoot: root)))
        XCTAssertNil(ScanResultCache.loadLastKnown(projectRoot: root), "a saved scan waits for trust")
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root)
        try "let later = 2\n".write(
            toFile: (root as NSString).appendingPathComponent("later.swift"),
            atomically: true,
            encoding: .utf8
        )

        let scanner = RepoScanner(startupScanDelayNanoseconds: 0, scanProvider: { _, _ in nil }, mayScan: { _ in true })
        scanner.configure(projectRoot: root)
        let restored = await scanner.resultAfterLoadingCache()
        XCTAssertEqual(restored?.scanCoverage, .stale)
        scanner.scan()

        // Once the file list matches again, a new process must not mistake
        // the failed refresh's old scan for complete coverage.
        try FileManager.default.removeItem(atPath: (root as NSString).appendingPathComponent("later.swift"))
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ScanResultCache.loadCached(projectRoot: root)?.scanCoverage != .stale
            && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(scanner.scanResult?.scanCoverage, .stale)
        XCTAssertEqual(scanner.scanResult?.files.map(\.relativePath), ["main.swift"])
        XCTAssertEqual(ScanResultCache.loadCached(projectRoot: root)?.scanCoverage, .stale)
        XCTAssertEqual(ScanResultCache.cacheStatus(projectRoot: root), .stale(addedOrChanged: 0, removed: 0))
    }

    // MARK: - String.countLines Tests

    func testCountLinesEmpty() {
        XCTAssertEqual("".countLines(), 0)
    }

    func testCountLinesSingleLine() {
        XCTAssertEqual("hello".countLines(), 1)
    }

    func testCountLinesMultipleLines() {
        XCTAssertEqual("a\nb\nc".countLines(), 3)
    }

    func testCountLinesTrailingNewline() {
        XCTAssertEqual("a\nb\n".countLines(), 2)
    }

    func testCountLinesOnlyNewlines() {
        XCTAssertEqual("\n\n\n".countLines(), 3)
    }
}
