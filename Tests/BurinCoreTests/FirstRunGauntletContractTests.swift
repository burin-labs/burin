//
//  FirstRunGauntletContractTests.swift
//  BurinCoreTests
//
//  The gauntlet's own reporting rules. These are the parts a CI gate depends on
//  being exactly right: that a skip never reads as a pass, that the exit code
//  names the failing stage, and that a placeholder failure message is rejected.
//

import XCTest
@testable import BurinCore

final class FirstRunGauntletContractTests: XCTestCase {

    // MARK: - Exit codes

    func testExitCodeIsZeroWhenNothingFailed() {
        XCTAssertEqual(FirstRunGauntletReport.exitCode(forFirstFailure: nil), 0)
    }

    func testExitCodeIdentifiesTheFailingStage() {
        for (index, stage) in FirstRunGauntletStageID.allCases.enumerated() {
            XCTAssertEqual(
                FirstRunGauntletReport.exitCode(forFirstFailure: stage),
                Int32(10 + index),
                "\(stage.rawValue) should map to a stage-identifying exit code"
            )
        }
    }

    func testEveryStageHasADistinctExitCode() {
        let codes = FirstRunGauntletStageID.allCases.map {
            FirstRunGauntletReport.exitCode(forFirstFailure: $0)
        }
        XCTAssertEqual(Set(codes).count, codes.count)
        XCTAssertFalse(codes.contains(0), "no failing stage may report the success code")
    }

    // MARK: - Report accounting

    /// A gate that counted passes and failures alone would read a run whose
    /// stages all skipped as clean. The report separates the three states and
    /// publishes how many stages actually executed.
    func testSkippedStagesAreNeverCountedAsPassed() {
        let report = makeReport(statuses: [
            StageSpec(id: .harnBinary, status: .passed),
            StageSpec(id: .runtimeProjection, status: .failed, cause: .bundledRuntimeMissing),
            StageSpec(id: .credentialGrant, status: .skipped),
            StageSpec(id: .sessionNew, status: .skipped),
            StageSpec(id: .firstTurn, status: .skipped),
            StageSpec(id: .typedFailureSurfacing, status: .skipped)
        ])
        XCTAssertEqual(report.stagesPassed, 1)
        XCTAssertEqual(report.stagesFailed, 1)
        XCTAssertEqual(report.stagesSkipped, 4)
        XCTAssertEqual(report.stagesExecuted, 2)
        XCTAssertEqual(report.exitCode, 11)
        XCTAssertEqual(report.firstFailure, .runtimeProjection)
        XCTAssertEqual(report.firstFailureCause, .bundledRuntimeMissing)
    }

    func testExitCodeTracksTheFirstFailureInStageOrderNotTheLast() {
        let report = makeReport(statuses: [
            StageSpec(id: .harnBinary, status: .passed),
            StageSpec(id: .runtimeProjection, status: .passed),
            StageSpec(id: .credentialGrant, status: .failed, cause: .credentialProjectionFailed),
            StageSpec(id: .sessionNew, status: .passed),
            StageSpec(id: .firstTurn, status: .failed, cause: .turnProducedNoToolCall),
            StageSpec(id: .typedFailureSurfacing, status: .passed)
        ])
        XCTAssertEqual(report.firstFailure, .credentialGrant)
        XCTAssertEqual(report.exitCode, 12)
        XCTAssertEqual(report.stagesExecuted, 6)
    }

    func testReportRoundTripsThroughItsJSONLine() throws {
        let report = makeReport(statuses: [StageSpec(id: .harnBinary, status: .passed)])
        let line = try report.jsonLine()
        XCTAssertFalse(line.contains("\n"), "the machine summary must be exactly one line")
        let decoded = try JSONDecoder().decode(
            FirstRunGauntletReport.self,
            from: Data(line.utf8)
        )
        XCTAssertEqual(decoded.gauntlet, "first-run")
        XCTAssertEqual(decoded.schemaVersion, FirstRunGauntletReport.currentSchemaVersion)
        XCTAssertEqual(decoded.stagesExecuted, 1)
    }

    // MARK: - Prerequisites

    func testOnlyExplicitCataloguedKeylessLocalRoutesOptIntoAFreeLiveTurn() {
        let registry = ProviderRegistry.bundledCatalogRegistry()
        for provider in ["ollama", "llamacpp", "mlx"] {
            let gauntlet = FirstRunGauntlet(options: .init(provider: provider))
            XCTAssertEqual(gauntlet.keylessLocalProvider(registry: registry)?.name, provider)
            XCTAssertTrue(gauntlet.liveProviderSmokeRequested)
        }
        for provider in [nil, "openai", "not-a-provider"] as [String?] {
            let gauntlet = FirstRunGauntlet(options: .init(provider: provider))
            XCTAssertNil(gauntlet.keylessLocalProvider(registry: registry))
            XCTAssertFalse(gauntlet.liveProviderSmokeRequested)
        }
    }

    func testKeylessLocalCredentialStageReportsNoGrantAndDoesNotClaimInference() async {
        let gauntlet = FirstRunGauntlet(options: .init(provider: "ollama"))
        var context = FirstRunGauntletContext()
        let outcome = await gauntlet.probeCredentialGrant(context: &context)
        XCTAssertEqual(outcome.facts["credential_required"], "false")
        XCTAssertEqual(outcome.facts["credential_grant_status"], "not_required")
        XCTAssertEqual(outcome.facts["granted_count"], "0")
        XCTAssertTrue(context.projectedCredentialEnvironment.isEmpty)
        XCTAssertEqual(context.grantedProviders, [])
        XCTAssertNil(outcome.facts["reply_characters"])
    }

    func testLocalSelectionRequiresMeasuredInventoryInsteadOfAnUninstalledDefault() async throws {
        let registry = ProviderRegistry.bundledCatalogRegistry()
        let readiness = try JSONDecoder().decode(
            FirstRunGauntletLocalReadiness.self,
            from: Data("""
                {"provider":"ollama","ok":true,"status":"ok","served_models":["devstral-small-2:24b"]}
                """.utf8)
        )
        let model = try await FirstRunGauntlet.installedLocalModel(
            provider: "ollama", readiness: readiness, registry: registry
        )
        XCTAssertEqual(model?.provider, "ollama")
        XCTAssertEqual(model?.modelID, "devstral-small-2:24b")
        for invalid in [
            FirstRunGauntletLocalReadiness(provider: "ollama", ok: false, status: "unreachable", servedModels: readiness.servedModels),
            FirstRunGauntletLocalReadiness(provider: "mlx", ok: true, status: "ok", servedModels: readiness.servedModels),
            FirstRunGauntletLocalReadiness(provider: "ollama", ok: true, status: "ok", servedModels: []),
            FirstRunGauntletLocalReadiness(provider: "ollama", ok: true, status: "ok", servedModels: ["not-in-the-catalog"])
        ] {
            let missing = try await FirstRunGauntlet.installedLocalModel(provider: "ollama", readiness: invalid, registry: registry)
            XCTAssertNil(missing)
        }
        XCTAssertThrowsError(try JSONDecoder().decode(
            FirstRunGauntletLocalReadiness.self,
            from: Data("{\"provider\":\"ollama\",\"ok\":true,\"status\":\"ok\"}".utf8)
        ))
    }

    /// An offline turn replays the model and calls no provider. Letting a
    /// credential failure gate it would hide a broken turn behind a broken
    /// keyring and report one defect where there are two.
    func testCredentialGrantDoesNotGateTheOfflineTurnStages() {
        let offlineStages: [FirstRunGauntletStageID] = [
            .harnBinary, .runtimeProjection, .sessionNew, .firstTurn, .typedFailureSurfacing
        ]
        for stage in offlineStages {
            XCTAssertFalse(
                stage.prerequisites.contains(.credentialGrant),
                "\(stage.rawValue) runs offline and must not depend on credential_grant"
            )
        }
    }

    func testEveryStagePrerequisiteRunsEarlierThanTheStageItself() {
        let order = FirstRunGauntletStageID.allCases
        for stage in order {
            guard let stageIndex = order.firstIndex(of: stage) else {
                return XCTFail("\(stage.rawValue) is missing from allCases")
            }
            for prerequisite in stage.prerequisites {
                guard let prerequisiteIndex = order.firstIndex(of: prerequisite) else {
                    return XCTFail("\(prerequisite.rawValue) is missing from allCases")
                }
                XCTAssertLessThan(
                    prerequisiteIndex,
                    stageIndex,
                    "\(stage.rawValue) cannot depend on the later stage \(prerequisite.rawValue)"
                )
            }
        }
    }

    func testTurnStagesRequireASession() {
        XCTAssertEqual(
            FirstRunGauntletStageID.firstTurn.prerequisites,
            [.harnBinary, .runtimeProjection, .sessionNew]
        )
    }

    /// The live turn is the only stage that calls a provider, so it is the only
    /// one a missing credential legitimately blocks.
    func testOnlyTheLiveTurnDependsOnACredential() {
        let dependents = FirstRunGauntletStageID.allCases.filter {
            $0.prerequisites.contains(.credentialGrant)
        }
        XCTAssertEqual(dependents, [.liveProviderTurn])
    }

    func testLiveTurnRunsLastSoItNeverPrecedesAnOfflineStage() {
        XCTAssertEqual(FirstRunGauntletStageID.allCases.last, .liveProviderTurn)
    }

    // MARK: - Untyped failure detection

    /// The shapes this gauntlet exists to reject, including the exact string
    /// from the dogfood session that sent the real cause to stderr.
    func testPlaceholderFailureMessagesAreRejected() {
        let placeholders = [
            "unknown",
            "Unknown",
            "  unknown error  ",
            "exception",
            "unknown: exception",
            "Agent stopped (unknown): exception",
            "agent stopped (unknown): something",
            "an error occurred",
            "error",
            "failed",
            ""
        ]
        for message in placeholders {
            XCTAssertTrue(
                FirstRunGauntlet.isUntypedExplanation(message),
                "\"\(message)\" names no cause and must not pass the stage"
            )
        }
    }

    func testMessagesThatNameACauseAreAccepted() {
        let named = [
            "LLM_MOCK_FIXTURE: unable to read /tmp/absent.jsonl",
            "Harn VM binary not found. Install harn or run scripts/fetch-harn.sh",
            "Bundled Harn runtime package is absent",
            "SessionStart hook blocked: policy refused the run",
            "Workspace is untrusted"
        ]
        for message in named {
            XCTAssertFalse(
                FirstRunGauntlet.isUntypedExplanation(message),
                "\"\(message)\" names a cause and must pass the stage"
            )
        }
    }

    // MARK: - Coverage honesty

    /// A green run must not read as full coverage. The tiers no executable
    /// target can reach are published in the report itself.
    func testCoverageDeclaresTheUnreachableCredentialTiers() {
        let coverage = FirstRunGauntletCoverage.current
        XCTAssertFalse(coverage.uncoveredCredentialTiers.isEmpty)
        XCTAssertFalse(coverage.outOfScopeSurfaces.isEmpty)
        XCTAssertTrue(
            coverage.uncoveredCredentialTiers.contains { $0.contains("native_durable_store") },
            "the app's durable credential store is unreachable and must be declared"
        )
        XCTAssertTrue(
            coverage.coveredCredentialTiers.contains("dotenv_candidate_search"),
            "file-tier candidate search lives in BurinCore and must be claimed"
        )
        XCTAssertFalse(
            coverage.uncoveredCredentialTiers.contains { $0.contains("dotenv_candidate_search") },
            "dotenv candidate search is no longer an app-only gap"
        )
    }

    // MARK: - Provenance

    /// Every stage must say what decided it. A blank provenance sends a future
    /// reader back to the source, which is the cost this field exists to remove.
    func testEveryStageDeclaresWhatProducedItsVerdict() {
        for stage in FirstRunGauntletStageID.allCases {
            XCTAssertFalse(
                stage.verdictProvenance.trimmingCharacters(in: .whitespaces).isEmpty,
                "\(stage.rawValue) reports no provenance"
            )
        }
    }

    /// The provenance must reach the JSON summary, because that artifact is the
    /// only thing CI keeps.
    func testProvenanceTravelsInTheMachineSummary() throws {
        let report = makeReport(statuses: [StageSpec(id: .runtimeProjection, status: .passed)])
        let line = try report.jsonLine()
        XCTAssertTrue(
            line.contains("AgentRuntimeReadiness"),
            "the runtime stage's provenance should name the validator owner in the JSON line"
        )
    }

    // MARK: - Skip cascades

    /// A stage held back by a *skipped* prerequisite has not proved anything is
    /// broken. Reporting it as `precedingStageFailed` would accuse a healthy
    /// run — the shape a CI run takes every time, since `credential_grant`
    /// skips there by contract and `live_provider_turn` sits behind it.
    func testASkippedPrerequisiteIsReportedAsASkipNotAFailure() {
        XCTAssertEqual(
            FirstRunGauntletSkipReason.forUnmetPrerequisites([.skipped]),
            .precedingStageSkipped
        )
        XCTAssertEqual(
            FirstRunGauntletSkipReason.forUnmetPrerequisites([.skipped, .skipped]),
            .precedingStageSkipped
        )
    }

    /// One failure is enough. The stage would not have run regardless of how
    /// the other prerequisites resolved, so the failure is the report.
    func testAnyFailedPrerequisiteOutranksASkippedOne() {
        XCTAssertEqual(
            FirstRunGauntletSkipReason.forUnmetPrerequisites([.failed]),
            .precedingStageFailed
        )
        XCTAssertEqual(
            FirstRunGauntletSkipReason.forUnmetPrerequisites([.skipped, .failed]),
            .precedingStageFailed
        )
        XCTAssertEqual(
            FirstRunGauntletSkipReason.forUnmetPrerequisites([.failed, .skipped]),
            .precedingStageFailed
        )
    }

    // MARK: - Helpers

    private struct StageSpec {
        let id: FirstRunGauntletStageID
        let status: FirstRunGauntletStatus
        var cause: FirstRunGauntletCause?
    }

    private func makeReport(statuses: [StageSpec]) -> FirstRunGauntletReport {
        FirstRunGauntletReport(
            mode: "offline",
            harnVersion: "harn 0.0.0-test",
            projectRoot: "/tmp/first-run-gauntlet-tests",
            stages: statuses.map { spec in
                FirstRunGauntletStageResult(
                    id: spec.id,
                    status: spec.status,
                    cause: spec.cause,
                    detail: "synthetic",
                    durationSeconds: 0
                )
            },
            coverage: .current,
            durationSeconds: 0
        )
    }
}
