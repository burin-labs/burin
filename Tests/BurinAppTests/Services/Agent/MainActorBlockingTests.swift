import XCTest
@testable import BurinApp
@testable import BurinCore

/// Regression cover for the two beachballs: bc#6609 (the first prompt froze the
/// window while provider credentials were staged through a helper process) and
/// bc#6610 (project open froze it while the session-history query, the
/// run-configuration walk, and the landing-file scan ran).
///
/// Each of those was a `@MainActor` function doing unbounded blocking work with
/// no suspension point, so the run loop never turned. These tests assert the
/// property that fixes it: the work now yields the main actor.
final class MainActorBlockingTests: XCTestCase {

    private var tempDir: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = NSTemporaryDirectory() + "BurinMainActorBlocking_\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tempDir)
        super.tearDown()
    }

    // MARK: - The falsifier itself

    /// Prove that owned blocking work has started off-main while its calling
    /// main-actor operation is still suspended.
    @MainActor
    private func assertMainActorReleased(
        by probe: BlockingOperationProbe,
        during body: @escaping @MainActor () async -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let bodyFinished = MutexBox<Bool>(initialState: false)
        let operation = Task { @MainActor in
            await body()
            bodyFinished.withLock { $0 = true }
        }

        await probe.waitUntilStarted()
        XCTAssertEqual(
            probe.ranOnMainThread.withLock { $0 },
            false,
            "The owned blocking work must execute off the main thread.",
            file: file,
            line: line
        )
        XCTAssertFalse(
            bodyFinished.withLock { $0 },
            "The main-actor operation must remain suspended while owned work is in flight.",
            file: file,
            line: line
        )

        probe.release()
        await operation.value
        XCTAssertTrue(
            bodyFinished.withLock { $0 },
            "The operation must finish after its owned work is released.",
            file: file,
            line: line
        )
    }

    /// Non-vacuity: the probe records a direct blocking call as main-thread
    /// work. A detached coordinator releases it after observing the exact
    /// start event, so this control has no sleep or scheduling deadline.
    @MainActor
    func testFalsifierReportsNoTurnForWorkThatHoldsTheMainActor() async {
        let probe = BlockingOperationProbe()
        let release = Task.detached {
            await probe.waitUntilStarted()
            probe.release()
        }

        probe.blockUntilReleased()
        await release.value

        XCTAssertEqual(probe.ranOnMainThread.withLock { $0 }, true)
    }

    // MARK: - bc#6609, provider credential staging

    /// Staging a credential runs a Harn helper and waits on the system
    /// keychain. It must not run on the main thread.
    @MainActor
    func testCredentialProjectionDoesNotRunOnTheMainThread() async {
        let projector = ThreadRecordingCredentialProjector()

        // Non-vacuity: called directly from here, the recorder does observe the
        // main thread. So a `false` below is the hop, not a blind recorder.
        _ = projector.references(for: ["ANTHROPIC_API_KEY": "direct-call"])
        XCTAssertEqual(
            projector.sawMainThread.withLock { $0 },
            true,
            "The recorder must be able to see the main thread, or the assertion below proves nothing."
        )
        projector.sawMainThread.withLock { $0 = nil }

        _ = await HarnLLMEnvironment.resolve(
            providerName: "anthropic",
            modelName: "claude-haiku-4-5-20251001",
            credentialProjector: projector,
            credentialResolver: { _, _, _ in .init(envKey: "ANTHROPIC_API_KEY", value: "synthetic-value", supply: .saved) }
        )

        XCTAssertEqual(
            projector.sawMainThread.withLock { $0 },
            false,
            "Credential projection blocks on a helper process and the keychain; on the main thread that is a beachball."
        )
    }

    /// The product claim, stated as behavior rather than as thread identity: a
    /// projection that blocks for a long time no longer holds the window.
    @MainActor
    func testMainActorKeepsTurningWhileCredentialProjectionBlocks() async {
        let probe = BlockingOperationProbe()
        let projector = BlockingCredentialProjector(probe: probe)

        await assertMainActorReleased(by: probe) {
            _ = await HarnLLMEnvironment.build(
                providerName: "anthropic",
                modelName: "claude-haiku-4-5-20251001",
                credentialProjector: projector,
                credentialResolver: { _, _, _ in .init(envKey: "ANTHROPIC_API_KEY", value: "synthetic-value", supply: .saved) }
            )
        }
    }

    /// Getting off the main actor is not the whole fix. Projection also has to
    /// be serialized, because each staged item can raise its own macOS
    /// authorization dialog, and turns that overlap would stack them — the run
    /// of dialogs the report describes. Simply hopping off the main actor would
    /// satisfy the two tests above while letting four projections run at once.
    @MainActor
    func testConcurrentProjectionsNeverOverlap() async {
        let projector = OverlapDetectingCredentialProjector()

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    _ = await projector.projectedReferences(for: ["ANTHROPIC_API_KEY": "synthetic"])
                }
            }
        }

        XCTAssertEqual(projector.calls.withLock { $0 }, 4, "Every projection must actually have run.")
        XCTAssertEqual(
            projector.peakConcurrency.withLock { $0 },
            1,
            "Projections must not overlap, or their keychain prompts stack up (bc#6609)."
        )
    }

    /// Route projection is the one path that stays synchronous, because its
    /// projector is pure. Pin that it never reaches a blocking projector, so
    /// the sync signature cannot quietly regain a keychain call.
    @MainActor
    func testRouteProjectionStaysSynchronousAndTouchesNoCredentialStore() {
        let route = HarnLLMEnvironment.route(
            providerName: "anthropic",
            modelName: "claude-haiku-4-5-20251001"
        )
        XCTAssertEqual(route.modelID, "claude-haiku-4-5-20251001")
        XCTAssertEqual(route.catalogProvider, "anthropic")
    }

    // MARK: - bc#6610, project open

    /// The landing-file scan walks the project four levels deep and stats every
    /// candidate.
    @MainActor
    func testLandingScansYieldTheMainActor() async {
        let preferredProbe = BlockingOperationProbe()
        let suggestionsProbe = BlockingOperationProbe()
        let model = FileSystemModel(
            preferredLandingScanner: { rootPath in
                preferredProbe.blockUntilReleased()
                return "\(rootPath)/README.md"
            },
            landingSuggestionScanner: { rootPath, _, _, _ in
                suggestionsProbe.blockUntilReleased()
                return ["\(rootPath)/README.md"]
            }
        )
        model.rootPath = tempDir

        await assertMainActorReleased(by: preferredProbe) {
            _ = await model.preferredLandingFilePath()
        }
        await assertMainActorReleased(by: suggestionsProbe) {
            _ = await model.landingSuggestions(limit: 3)
        }
    }

    /// Run-configuration detection walks the tree for build markers and reads
    /// every manifest it finds.
    @MainActor
    func testRunConfigurationDetectionYieldsTheMainActor() async throws {
        try #"{"scripts":{"build":"tsc"}}"#.write(
            toFile: "\(tempDir!)/package.json",
            atomically: true,
            encoding: .utf8
        )
        let probe = BlockingOperationProbe()
        let manager = RunConfigurationManager(
            projectRoot: tempDir,
            configDirectory: tempDir,
            detectConfigurations: { path in
                probe.blockUntilReleased()
                return [RunConfiguration(name: "npm: build", command: "npm", arguments: "run build", workingDirectory: path)]
            }
        )

        await assertMainActorReleased(by: probe) {
            await manager.findConfigurations()
        }

        XCTAssertFalse(
            manager.configurations.isEmpty,
            "Detection must still find the package.json scripts it used to find."
        )
    }

    /// The session-history projection is a synchronous SQLite query over up to
    /// 500 sessions.
    @MainActor
    func testSessionHistoryProjectionYieldsTheMainActor() async {
        let probe = BlockingOperationProbe()
        let service = ChatHistoryService(projectRoot: tempDir) { _ in
            probe.blockUntilReleased()
            return []
        }

        await assertMainActorReleased(by: probe) {
            await service.load()
        }
    }

    // MARK: - bc#7090, metadata snapshot preparation

    /// The IDE builds agent context on the main actor, but loading the shared
    /// metadata snapshot reads the project filesystem. The window must keep
    /// turning while that read is delayed.
    @MainActor
    func testMetadataSnapshotPreparationYieldsTheMainActor() async {
        let probe = BlockingOperationProbe()

        await assertMainActorReleased(by: probe) {
            let snapshot = await DirectoryMetadataSnapshotLoader.load(
                projectRoot: self.tempDir,
                using: { _ in
                    probe.blockUntilReleased()
                    return DirectoryMetadataStore()
                }
            )
            XCTAssertNotNil(snapshot, "the prepared snapshot must still reach turn context")
        }
    }
}

// MARK: - Test doubles

/// Records whether `references(for:)` ran on the main thread. `nil` until it
/// has run at least once, so a projector that is never reached cannot be
/// mistaken for one that ran off-main.
private final class ThreadRecordingCredentialProjector: HarnProviderCredentialProjecting {
    let sawMainThread = MutexBox<Bool?>(initialState: nil)

    func references(for credentials: [String: String]) -> [String: String] {
        sawMainThread.withLock { $0 = Thread.isMainThread }
        return credentials.mapValues { _ in "harn-secret://test" }
    }
}

/// Records the highest number of projections that were ever in flight at once.
private final class OverlapDetectingCredentialProjector: HarnProviderCredentialProjecting {
    let peakConcurrency = MutexBox<Int>(initialState: 0)
    let calls = MutexBox<Int>(initialState: 0)
    private let inFlight = MutexBox<Int>(initialState: 0)

    func references(for credentials: [String: String]) -> [String: String] {
        let current = inFlight.withLock { count -> Int in
            count += 1
            return count
        }
        peakConcurrency.withLock { $0 = max($0, current) }
        calls.withLock { $0 += 1 }
        // Long enough that genuinely parallel projections would be caught
        // overlapping, short enough to keep the suite quick.
        Thread.sleep(forTimeInterval: 0.05)
        inFlight.withLock { $0 -= 1 }
        return credentials.mapValues { _ in "harn-secret://test" }
    }
}

/// Blocks its calling thread the way the real broker does while a keychain
/// dialog sits unanswered.
private final class BlockingCredentialProjector: HarnProviderCredentialProjecting {
    private let probe: BlockingOperationProbe

    init(probe: BlockingOperationProbe) {
        self.probe = probe
    }

    func references(for credentials: [String: String]) -> [String: String] {
        probe.blockUntilReleased()
        return credentials.mapValues { _ in "harn-secret://test" }
    }
}

/// A deterministic start/release barrier for synchronous work that must run
/// outside the main actor. AsyncStream makes the start edge awaitable without
/// blocking a cooperative executor; the semaphore deliberately blocks only
/// the worker whose liveness boundary the test owns.
private final class BlockingOperationProbe: @unchecked Sendable {
    let ranOnMainThread = MutexBox<Bool?>(initialState: nil)

    private let started: AsyncStream<Void>
    private let startedContinuation: AsyncStream<Void>.Continuation
    private let releaseSemaphore = DispatchSemaphore(value: 0)

    init() {
        (started, startedContinuation) = AsyncStream<Void>.makeStream()
    }

    func blockUntilReleased() {
        ranOnMainThread.withLock { $0 = Thread.isMainThread }
        startedContinuation.yield()
        releaseSemaphore.wait()
    }

    func waitUntilStarted() async {
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
    }

    func release() {
        releaseSemaphore.signal()
    }
}
