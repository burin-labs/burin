import XCTest
@testable import BurinCore

/// Staging helpers shared by the readiness suites.
///
/// The production stager reads `BurinCoreResources.bundle` directly, so a test
/// that injected only a fixture bundle would silently stage the shipped tree
/// instead — and the leg would report on a projection the test never built.
/// Every readiness test therefore injects this one.
enum ReadinessTestStaging {

    /// Stage a fixture's pipeline tree into a real package boundary, the way
    /// production staging does: a `harn.toml` at the root, the tree beneath it.
    static let fixtureStager: AgentRuntimeReadiness.TreeStager = { entryPipeline in
        let entry = URL(fileURLWithPath: entryPipeline).standardizedFileURL
        // .../<resources>/pipelines/mode/<entry>.harn -> .../<resources>
        let resources = entry
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let packageRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("readiness-stage-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: packageRoot, withIntermediateDirectories: true)
            try "[package]\nname = \"fixture\"\nversion = \"0.1.0\"\n".write(
                to: packageRoot.appendingPathComponent("harn.toml"),
                atomically: true,
                encoding: .utf8
            )
            try FileManager.default.copyItem(
                at: resources.appendingPathComponent("pipelines", isDirectory: true),
                to: packageRoot.appendingPathComponent("pipelines", isDirectory: true)
            )
        } catch {
            return nil
        }
        return AgentRuntimeReadiness.StagedTree(packageRoot: packageRoot) {
            try? FileManager.default.removeItem(at: packageRoot)
        }
    }

    /// Walk ancestors for a `harn.toml`, the way Harn resolves a package root.
    static func manifestAbove(_ path: String) -> String? {
        var directory = URL(fileURLWithPath: path).standardizedFileURL.deletingLastPathComponent()
        while directory.path != "/" {
            let candidate = directory.appendingPathComponent("harn.toml")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate.path }
            directory = directory.deletingLastPathComponent()
        }
        return nil
    }
}

/// Where the pipeline-tree readiness leg looks, and at how many entries.
///
/// Both properties were wrong in ways a development checkout could not show.
final class AgentRuntimeReadinessPackageBoundaryTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("readiness-boundary-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
        try super.tearDownWithError()
    }

    private let healthyPackages: @Sendable (String)
        -> AgentRuntimeReadiness.DoctorResult = { _ in .healthy }

    /// A resource root carrying the artifacts both legs look for, plus whatever
    /// mode entries the caller wants present.
    private func makeBundle(modeEntries: [String] = ["auto.harn"]) throws -> Bundle {
        let bundleURL = root.appendingPathComponent("Resources.bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        try "[package]\nname = \"burin_code_runtime\"\nversion = \"0.1.0\"\n".write(
            to: bundleURL.appendingPathComponent("harn-runtime.toml"),
            atomically: true,
            encoding: .utf8
        )
        try "{\"capabilities\":[]}\n".write(
            to: bundleURL.appendingPathComponent("harn-static-check-capabilities.json"),
            atomically: true,
            encoding: .utf8
        )

        // The packages leg runs first and blocks on an incomplete projection.
        // Without these the tree leg is never reached, and a test about the
        // tree leg would be measuring the packages leg instead.
        let state = bundleURL.appendingPathComponent("harn-package-state", isDirectory: true)
        let project = state.appendingPathComponent("project", isDirectory: true)
        let packageState = state.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: packageState, withIntermediateDirectories: true)
        try "version = 5\n".write(
            to: project.appendingPathComponent("harn.lock"),
            atomically: true,
            encoding: .utf8
        )
        try "schema_version = 1\ngeneration = \"generation-test\"\n".write(
            to: packageState.appendingPathComponent("package-current.toml"),
            atomically: true,
            encoding: .utf8
        )
        let modes = bundleURL
            .appendingPathComponent("pipelines", isDirectory: true)
            .appendingPathComponent("mode", isDirectory: true)
        try FileManager.default.createDirectory(at: modes, withIntermediateDirectories: true)
        for entry in modeEntries {
            try "fn main(harness: Harness) { }\n".write(
                to: modes.appendingPathComponent(entry),
                atomically: true,
                encoding: .utf8
            )
        }
        return try XCTUnwrap(Bundle(url: bundleURL))
    }

    /// Harn resolves a package root by walking ancestors for a `harn.toml`, and
    /// the resource tree deliberately has none — `stageBundledPipeline` exists
    /// precisely so a bundled pipeline gets a boundary without one being placed
    /// in Burin's source tree.
    ///
    /// Checked in place, an installed app therefore has no project root above
    /// its pipelines, `@prompts/...` assets and the imports reaching them fail
    /// to resolve, and the resulting `HARN-MOD-001` reads as a torn tree. The
    /// gate then blocks every turn and tells the user to re-run setup for a
    /// runtime that is perfectly intact.
    ///
    /// A development checkout hides this, because the repo's own root
    /// `harn.toml` is found by walking up out of `.build`. So the invariant is
    /// asserted rather than observed.
    func testTheValidatorIsHandedAPathInsideAPackageBoundary() throws {
        let bundle = try makeBundle()
        let resources = try XCTUnwrap(bundle.resourceURL).standardizedFileURL

        // Both facts are captured while the check runs: the staged boundary is
        // torn down when `assess` returns, so asking afterwards would report a
        // missing manifest for a tree that no longer exists.
        let observations = MutexBox<[(path: String, manifest: String?)]>(initialState: [])
        let outcome = AgentRuntimeReadiness.assess(
            bundle: bundle,
            fileManager: .default,
            doctor: healthyPackages,
            stage: ReadinessTestStaging.fixtureStager,
            pipelineTree: { entry, _ in
                observations.withLock {
                    $0.append((entry, ReadinessTestStaging.manifestAbove(entry)))
                }
                return .intact
            }
        )
        XCTAssertTrue(outcome.allowsTurn)

        let seen = observations.withLock { $0 }
        XCTAssertFalse(seen.isEmpty, "the leg checked nothing at all")
        for observation in seen {
            XCTAssertFalse(
                observation.path.hasPrefix(resources.path),
                "the validator was handed the resource tree in place (\(observation.path)); a "
                    + "shipped app has no harn.toml above that, so an intact projection reads torn"
            )
            XCTAssertNotNil(
                observation.manifest,
                "no harn.toml above \(observation.path); Harn cannot resolve a package root"
            )
        }
    }

    /// Harn accepts a directory target and checks every source below it in one
    /// process. Passing the staged mode directory preserves coverage of new
    /// entries without rebuilding the same module graph once per entry.
    func testEveryShippedModeEntrySharesOneDirectoryCheck() throws {
        let bundle = try makeBundle(modeEntries: ["auto.harn", "research.harn", "bootstrap.harn"])
        // Compiled artifacts share the directory and are not entries a turn
        // resolves to.
        let modes = try XCTUnwrap(bundle.resourceURL)
            .appendingPathComponent("pipelines", isDirectory: true)
            .appendingPathComponent("mode", isDirectory: true)
        try "not a source\n".write(
            to: modes.appendingPathComponent("auto.harnbc"),
            atomically: true,
            encoding: .utf8
        )

        let checked = MutexBox<[(path: String, names: Set<String>)]>(initialState: [])
        _ = AgentRuntimeReadiness.assess(
            bundle: bundle,
            fileManager: .default,
            doctor: healthyPackages,
            stage: ReadinessTestStaging.fixtureStager,
            pipelineTree: { target, _ in
                let names = (try? Set(FileManager.default.contentsOfDirectory(atPath: target))) ?? []
                checked.withLock { $0.append((target, names)) }
                return .intact
            }
        )

        let targets = checked.withLock { $0 }
        XCTAssertEqual(targets.count, 1, "one projection needs one Harn checker process")
        let target = try XCTUnwrap(targets.first)
        XCTAssertEqual((target.path as NSString).lastPathComponent, "mode")
        XCTAssertTrue(target.names.isSuperset(of: ["auto.harn", "research.harn", "bootstrap.harn"]))
        XCTAssertTrue(target.names.contains("auto.harnbc"), "the real mixed directory shape reaches Harn")
    }

    /// A torn verdict from the aggregate mode check blocks the turn.
    func testATearInTheModeDirectoryBlocksTheTurn() throws {
        let bundle = try makeBundle(modeEntries: ["auto.harn", "research.harn"])

        let outcome = AgentRuntimeReadiness.assess(
            bundle: bundle,
            fileManager: .default,
            doctor: healthyPackages,
            stage: ReadinessTestStaging.fixtureStager,
            pipelineTree: { target, _ in
                XCTAssertEqual((target as NSString).lastPathComponent, "mode")
                return .torn(diagnostic: "error[HARN-MOD-001]: unresolved import")
            }
        )

        XCTAssertFalse(outcome.allowsTurn)
        XCTAssertEqual(outcome.blocker?.cause, .pipelineTreeTorn)
    }

    /// Staging is the leg's own machinery, not a verdict about the runtime. A
    /// failure there must not invent a blocker the user cannot act on.
    func testAStagingFailureFailsOpen() throws {
        let bundle = try makeBundle()

        let outcome = AgentRuntimeReadiness.assess(
            bundle: bundle,
            fileManager: .default,
            doctor: healthyPackages,
            stage: { _ in nil },
            pipelineTree: { _, _ in
                XCTFail("the leg must not check anything without a boundary")
                return .intact
            }
        )

        XCTAssertTrue(outcome.allowsTurn)
        XCTAssertNil(outcome.blocker)
    }
}
