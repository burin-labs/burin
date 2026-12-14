import XCTest
@testable import BurinCore

/// The first turn is where a torn runtime projection is discovered today. These
/// pin that a readiness check sees it first, and that what it presents is a
/// product remedy rather than the validator's own vocabulary.
final class AgentRuntimeReadinessTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("readiness-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
        try super.tearDownWithError()
    }

    // MARK: - Fixtures

    /// A bundle-shaped resource root carrying the three artifacts Burin's
    /// bundled runtime projection is made of.
    private func makeProjectionBundle(
        lockNames: [String],
        entryPipelinePresent: Bool = true
    ) throws -> Bundle {
        let bundleURL = root.appendingPathComponent(
            "Resources-\(UUID().uuidString).bundle",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)

        let manifest = """
            [package]
            name = "burin_code_runtime"
            version = "0.1.0"

            [dependencies]
            harn-github-connector = { git = "https://example.invalid/gh", rev = "v0.8.2" }
            harn-gitlab-connector = { git = "https://example.invalid/gl", rev = "abc123" }
            """
        try manifest.write(
            to: bundleURL.appendingPathComponent("harn-runtime.toml"),
            atomically: true,
            encoding: .utf8
        )

        let state = bundleURL.appendingPathComponent("harn-package-state", isDirectory: true)
        let project = state.appendingPathComponent("project", isDirectory: true)
        let packageState = state.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: packageState, withIntermediateDirectories: true)

        // The pipeline tree the second leg checks, plus the capability surface
        // it must be checked against. A fixture without both would exercise the
        // leg's give-up paths instead of the leg.
        let modes = bundleURL
            .appendingPathComponent("pipelines", isDirectory: true)
            .appendingPathComponent("mode", isDirectory: true)
        try FileManager.default.createDirectory(at: modes, withIntermediateDirectories: true)
        if entryPipelinePresent {
            try "fn main(harness: Harness) { }\n".write(
                to: modes.appendingPathComponent("auto.harn"),
                atomically: true,
                encoding: .utf8
            )
        }
        try "{\"capabilities\":[]}\n".write(
            to: bundleURL.appendingPathComponent("harn-static-check-capabilities.json"),
            atomically: true,
            encoding: .utf8
        )

        let lock = lockNames
            .map { "[[package]]\nname = \"\($0)\"\n" }
            .joined(separator: "\n")
        try "version = 5\n\n\(lock)".write(
            to: project.appendingPathComponent("harn.lock"),
            atomically: true,
            encoding: .utf8
        )
        try "schema_version = 1\ngeneration = \"generation-test\"\n".write(
            to: packageState.appendingPathComponent("package-current.toml"),
            atomically: true,
            encoding: .utf8
        )

        return try XCTUnwrap(Bundle(url: bundleURL))
    }

    /// Both declared connectors resolved.
    private func intactBundle() throws -> Bundle {
        try makeProjectionBundle(lockNames: ["harn-github-connector", "harn-gitlab-connector"])
    }

    /// The reported failure: an interrupted setup left a lock that resolves
    /// fewer packages than the manifest declares.
    private func tornBundle() throws -> Bundle {
        try makeProjectionBundle(lockNames: ["harn-github-connector"])
    }

    /// A validator that finds nothing wrong, for the tests that are about the
    /// other leg.
    private let intactTree: @Sendable (String, String)
        -> AgentRuntimeReadiness.PipelineTreeResult = { _, _ in .intact }

    /// A `package doctor` that finds nothing wrong, for the tests about the
    /// pipeline-tree leg.
    private let healthyPackages: @Sendable (String)
        -> AgentRuntimeReadiness.DoctorResult = { _ in .healthy }

    // MARK: - The falsifier

    func testATornProjectionSatisfiesEveryArtifactTheShippingCheckLooksFor() throws {
        let torn = try tornBundle()
        let resources = try XCTUnwrap(torn.resourceURL)

        // These three files are the runtime-projection subset of the shipping
        // existence check. A torn lock still has every path that check looks
        // for; lock *contents* are AgentRuntimeReadiness's job. Bundle
        // projection is a separate completeness gate over the same resource root.
        for relative in [
            "harn-runtime.toml",
            "harn-package-state/project/harn.lock",
            "harn-package-state/state/package-current.toml"
        ] {
            XCTAssertTrue(
                FileManager.default.fileExists(
                    atPath: resources.appendingPathComponent(relative).path
                ),
                "\(relative) must be present for this to be the torn case rather than the absent one"
            )
        }

        // And the lock really is short one declared dependency.
        let lock = try String(
            contentsOf: resources.appendingPathComponent("harn-package-state/project/harn.lock"),
            encoding: .utf8
        )
        XCTAssertTrue(lock.contains("harn-github-connector"))
        XCTAssertFalse(lock.contains("harn-gitlab-connector"))
    }

    // MARK: - The check

    func testAHealthyVerdictLetsTheTurnStart() throws {
        let outcome = AgentRuntimeReadiness.assess(
            bundle: try intactBundle(),
            fileManager: .default,
            doctor: { _ in .healthy },
            pipelineTree: intactTree
        )

        XCTAssertEqual(outcome, .ok)
    }

    func testTheValidatorIsHandedTheRealProjectionRatherThanAnEmptyDirectory() throws {
        let inspected = MutexBox<[String]>(initialState: [])
        _ = AgentRuntimeReadiness.assess(
            bundle: try tornBundle(),
            fileManager: .default,
            doctor: { workingDirectory in
                let staged = ["harn.toml", "harn.lock", ".harn/package-current.toml"].filter {
                    FileManager.default.fileExists(
                        atPath: (workingDirectory as NSString).appendingPathComponent($0)
                    )
                }
                inspected.withLock { $0 = staged }
                return .healthy
            },
            pipelineTree: intactTree
        )

        XCTAssertEqual(
            inspected.withLock { $0 },
            ["harn.toml", "harn.lock", ".harn/package-current.toml"],
            "a check that runs the validator against an incomplete staging proves nothing"
        )
    }

    func testAnUnhealthyVerdictBlocksTheTurnWithASetupRemedy() throws {
        let harnWording = "stale-lockfile: harn.lock is missing an entry for harn-gitlab-connector "
            + "— run `harn install` to refresh harn.lock"
        let outcome = AgentRuntimeReadiness.assess(
            bundle: try tornBundle(),
            fileManager: .default,
            doctor: { _ in .unhealthy(diagnostic: harnWording) },
            pipelineTree: intactTree
        )

        let blocker = try XCTUnwrap(outcome.blocker)
        XCTAssertTrue(blocker.summary.contains("agent runtime is incomplete"))
        XCTAssertEqual(blocker.remedy, HarnPromptFailureNotice.runtimeSetupRemedy)
        XCTAssertTrue(blocker.message.contains("make setup"))

        // Harn's own wording is kept, but only where diagnostics belong.
        XCTAssertEqual(blocker.diagnostic, harnWording)
        XCTAssertFalse(blocker.message.contains("stale-lockfile"))
        XCTAssertFalse(blocker.message.contains("harn.lock"))
        XCTAssertFalse(blocker.message.contains("harn install"))
    }

    func testAMissingRuntimeBlocksWithTheSameRemedyTheTurnWouldHaveGiven() throws {
        let outcome = AgentRuntimeReadiness.assess(
            bundle: try intactBundle(),
            fileManager: .default,
            doctor: { _ in .runtimeMissing },
            pipelineTree: intactTree
        )

        let blocker = try XCTUnwrap(outcome.blocker)
        XCTAssertTrue(blocker.summary.contains("not installed"))
        XCTAssertEqual(blocker.remedy, HarnPromptFailureNotice.runtimeSetupRemedy)
    }

    func testAProbeThatCannotRunFailsOpenRatherThanInventingABlocker() throws {
        let outcome = AgentRuntimeReadiness.assess(
            bundle: try intactBundle(),
            fileManager: .default,
            doctor: { _ in .inconclusive("no such file") },
            pipelineTree: intactTree
        )

        XCTAssertEqual(
            outcome,
            .ok,
            "the readiness probe must never become the thing that blocks a turn"
        )
    }

    func testABundleMissingTheProjectionEntirelyBlocksAsNotInstalled() throws {
        let empty = root.appendingPathComponent("Empty.bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try "[package]\nname = \"x\"\n".write(
            to: empty.appendingPathComponent("harn-runtime.toml"),
            atomically: true,
            encoding: .utf8
        )
        let outcome = AgentRuntimeReadiness.assess(
            bundle: try XCTUnwrap(Bundle(url: empty)),
            fileManager: .default,
            doctor: { _ in
                XCTFail("there is nothing staged to validate")
                return .healthy
            },
            pipelineTree: intactTree
        )

        let blocker = try XCTUnwrap(outcome.blocker)
        XCTAssertTrue(blocker.summary.contains("not installed"))
    }

    // MARK: - The pipeline-tree leg

    func testTheTreeLegIsCheckedEvenWhenEveryPackageIsHealthy() throws {
        let seen = MutexBox<[String]>(initialState: [])
        let outcome = AgentRuntimeReadiness.assess(
            bundle: try intactBundle(),
            fileManager: .default,
            doctor: healthyPackages,
            stage: ReadinessTestStaging.fixtureStager,
            pipelineTree: { target, capabilities in
                seen.withLock { $0 = [target, capabilities] }
                return .intact
            }
        )

        XCTAssertEqual(outcome, .ok)
        let arguments = seen.withLock { $0 }
        XCTAssertEqual(arguments.count, 2, "the tree leg never ran")
        XCTAssertTrue(
            arguments[0].hasSuffix("pipelines/mode"),
            "the leg must check the complete shipped mode projection, got \(arguments[0])"
        )
        XCTAssertTrue(
            arguments[1].hasSuffix("harn-static-check-capabilities.json"),
            "without the capability surface the run reports failures Burin does implement"
        )
    }

    func testATornTreeBlocksTheTurnWithItsOwnCauseAndTheSharedRemedy() throws {
        let harnWording = "error[HARN-MOD-001]: preflight: unresolved import "
            + "'../lib/runtime/reflection'"
        let outcome = AgentRuntimeReadiness.assess(
            bundle: try intactBundle(),
            fileManager: .default,
            doctor: healthyPackages,
            stage: ReadinessTestStaging.fixtureStager,
            pipelineTree: { _, _ in .torn(diagnostic: harnWording) }
        )

        let blocker = try XCTUnwrap(outcome.blocker)
        XCTAssertEqual(blocker.cause, .pipelineTreeTorn)
        XCTAssertEqual(blocker.remedy, HarnPromptFailureNotice.runtimeSetupRemedy)
        XCTAssertEqual(blocker.diagnostic, harnWording)

        // Same user action as the packages case, and none of Harn's vocabulary.
        XCTAssertTrue(blocker.message.contains("make setup"))
        XCTAssertFalse(blocker.message.contains("HARN-MOD-001"))
        XCTAssertFalse(blocker.message.contains("import"))
        XCTAssertFalse(blocker.message.contains("pipeline"))
    }

    func testTornPackagesAreReportedWithTheirOwnCause() throws {
        let outcome = AgentRuntimeReadiness.assess(
            bundle: try tornBundle(),
            fileManager: .default,
            doctor: { _ in .unhealthy(diagnostic: "content-hash-mismatch") },
            pipelineTree: { _, _ in
                XCTFail("a user with torn packages gets one remedy, not two")
                return .intact
            }
        )

        XCTAssertEqual(try XCTUnwrap(outcome.blocker).cause, .materializedPackagesTorn)
    }

    func testAnEntryPipelineThatIsNotThereIsItselfATornTree() throws {
        let outcome = AgentRuntimeReadiness.assess(
            bundle: try makeProjectionBundle(
                lockNames: ["harn-github-connector", "harn-gitlab-connector"],
                entryPipelinePresent: false
            ),
            fileManager: .default,
            doctor: healthyPackages,
            stage: ReadinessTestStaging.fixtureStager,
            pipelineTree: { _, _ in
                XCTFail("there is no entry to hand the validator")
                return .intact
            }
        )

        // A missing entry is its own finding, not a torn tree: nothing was
        // resolved, so nothing inside the tree was found dangling.
        XCTAssertEqual(try XCTUnwrap(outcome.blocker).cause, .entryPipelineUnresolved)
    }

    func testATreeCheckThatFailsForAnyOtherReasonFailsOpen() throws {
        let outcome = AgentRuntimeReadiness.assess(
            bundle: try intactBundle(),
            fileManager: .default,
            doctor: healthyPackages,
            stage: ReadinessTestStaging.fixtureStager,
            pipelineTree: { _, _ in .inconclusive("version skew") }
        )

        XCTAssertEqual(
            outcome,
            .ok,
            "a readiness gate that blocks on its own confusion breaks the product it protects"
        )
    }

    // MARK: - Reading the validator, pinned to real captured output

    /// Verbatim `harn check --host-capabilities` output, captured from a real
    /// bundled projection with `pipelines/lib/runtime/reflection.harn` deleted.
    private static let capturedTornOutput = """
        error[HARN-MOD-001]: preflight: unresolved import '../lib/runtime/reflection'
           --> /tmp/torn/pipelines/mode/auto.harn:27:1
            |
         27 | import { maybe_write_run_reflection_for_turn } from "../lib/runtime/reflection"
            | ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ preflight
            = help: verify the import path and packaged module layout
        """

    /// Verbatim output from the same command run without the capability file —
    /// the reason that flag is not optional.
    private static let capturedNoCapabilitiesOutput = """
        error[HARN-CAP-005]: preflight: unknown host capability/operation \
        'agent.request_planner_question'
            --> /tmp/torn/pipelines/lib/host/runtime.harn:497:5
        """

    func testTheClassifierReadsRealTornOutputAsATornTree() throws {
        let result = AgentRuntimeReadiness.classifyPipelineCheck(
            exitCode: 1,
            output: Self.capturedTornOutput
        )

        guard case .torn(let diagnostic) = result else {
            return XCTFail("expected a torn verdict, got \(result)")
        }
        XCTAssertEqual(
            diagnostic,
            "error[HARN-MOD-001]: preflight: unresolved import '../lib/runtime/reflection'",
            "the trace surface keeps Harn's own first line"
        )
    }

    func testACapabilityComplaintIsNotReadAsATornTree() {
        XCTAssertEqual(
            AgentRuntimeReadiness.classifyPipelineCheck(
                exitCode: 1,
                output: Self.capturedNoCapabilitiesOutput
            ),
            .inconclusive("pipeline check exited 1 without HARN-MOD-001"),
            "misreading a capability gap as a torn tree would block every turn on this build"
        )
    }

    func testAZeroExitIsIntactRegardlessOfWhatWasPrinted() {
        XCTAssertEqual(
            AgentRuntimeReadiness.classifyPipelineCheck(exitCode: 0, output: "warning: whatever"),
            .intact
        )
    }

    // MARK: - Report shaping

    func testTheReportSurfacesTheFirstBlockerAsTheTurnGateMessage() {
        let blocked = ReadinessBlocker(
            cause: .materializedPackagesTorn,
            summary: "Runtime is incomplete.",
            remedy: "Run setup."
        )
        let report = ReadinessReport(findings: [
            ReadinessFinding(check: .agentRuntime, outcome: .blocked(blocked)),
            ReadinessFinding(check: .modelAccess, outcome: .ok)
        ])

        XCTAssertFalse(report.isReady)
        XCTAssertEqual(report.blockingMessage, "Runtime is incomplete. Run setup.")
    }

    func testASelfHealedCheckDoesNotBlockButStaysVisible() {
        let report = ReadinessReport(findings: [
            ReadinessFinding(
                check: .agentRuntime,
                outcome: .selfHealed(note: "Repaired the runtime.")
            )
        ])

        XCTAssertTrue(report.isReady)
        XCTAssertNil(report.blockingMessage)
        XCTAssertEqual(report.findings.first?.outcome, .selfHealed(note: "Repaired the runtime."))
    }

    func testEveryCheckReportsAndTheOrderIsStable() async {
        let readiness = SessionReadiness(checks: [
            StubReadinessCheck(id: .modelAccess, outcome: .ok),
            StubReadinessCheck(id: .agentRuntime, outcome: .ok)
        ])

        let report = await readiness.evaluate()

        XCTAssertEqual(report.findings.map(\.check), [.agentRuntime, .modelAccess])
    }

    func testAHealthyVerdictIsCachedButABlockedOneIsRederived() async {
        let calls = MutexBox<Int>(initialState: 0)
        let blocking = AgentRuntimeReadiness(probe: {
            calls.withLock { $0 += 1 }
            return .blocked(
                ReadinessBlocker(
                    cause: .materializedPackagesTorn,
                    summary: "No.",
                    remedy: "Fix it."
                )
            )
        })
        _ = await blocking.evaluate()
        _ = await blocking.evaluate()
        XCTAssertEqual(
            calls.withLock { $0 },
            2,
            "a user who ran the repair must not be told to run it again"
        )

        let healthyCalls = MutexBox<Int>(initialState: 0)
        let healthy = AgentRuntimeReadiness(probe: {
            healthyCalls.withLock { $0 += 1 }
            return .ok
        })
        _ = await healthy.evaluate()
        _ = await healthy.evaluate()
        XCTAssertEqual(healthyCalls.withLock { $0 }, 1)
    }

    func testConcurrentEvaluationsShareOneProbe() async {
        let calls = MutexBox<Int>(initialState: 0)
        let readiness = AgentRuntimeReadiness(probe: {
            calls.withLock { $0 += 1 }
            Thread.sleep(forTimeInterval: 0.05)
            return .ok
        })

        async let first = readiness.evaluate()
        async let second = readiness.evaluate()
        let outcomes = await [first, second]

        XCTAssertTrue(outcomes.allSatisfy(\.allowsTurn))
        XCTAssertEqual(calls.withLock { $0 }, 1)
    }
}

private struct StubReadinessCheck: ReadinessCheck {
    let id: ReadinessCheckID
    let outcome: ReadinessOutcome
    func evaluate() async -> ReadinessOutcome { outcome }
}
