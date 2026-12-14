import XCTest
@testable import BurinCore

final class AmbientAdvisorTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testDisabledGateStaysSilent() {
        let result = AmbientAdvisorEvaluator.evaluate(
            AmbientAdvisorEvaluationInput(
                enabled: false,
                now: now,
                agentIsProcessing: false,
                signals: [diagnosticSignal]
            )
        )

        XCTAssertNil(result.tip)
        XCTAssertEqual(result.suppressionReason, .disabled)
    }

    func testAgentAndRecentTypingSuppressTips() {
        let busy = AmbientAdvisorEvaluator.evaluate(
            AmbientAdvisorEvaluationInput(
                enabled: true,
                now: now,
                agentIsProcessing: true,
                signals: [diagnosticSignal]
            )
        )
        XCTAssertNil(busy.tip)
        XCTAssertEqual(busy.suppressionReason, .agentBusy)

        let typing = AmbientAdvisorEvaluator.evaluate(
            AmbientAdvisorEvaluationInput(
                enabled: true,
                now: now,
                agentIsProcessing: false,
                lastUserActivityAt: now.addingTimeInterval(-2),
                signals: [diagnosticSignal]
            )
        )
        XCTAssertNil(typing.tip)
        XCTAssertEqual(typing.suppressionReason, .activeUserInput)
    }

    func testCooldownSuppressesSecondTipWithinWindow() {
        let result = AmbientAdvisorEvaluator.evaluate(
            AmbientAdvisorEvaluationInput(
                enabled: true,
                now: now,
                agentIsProcessing: false,
                lastPresentedAt: now.addingTimeInterval(-60),
                signals: [diagnosticSignal]
            )
        )

        XCTAssertNil(result.tip)
        XCTAssertEqual(result.suppressionReason, .cooldown)
    }

    func testHighestConfidenceSignalWins() {
        let context = AmbientAdvisorSignal(
            id: "context",
            title: "Context",
            message: "Context is stale.",
            actionTitle: "Open Context",
            action: .openContextWorkbench,
            source: "test",
            confidence: 0.91,
            priority: 90
        )

        let result = AmbientAdvisorEvaluator.evaluate(
            AmbientAdvisorEvaluationInput(
                enabled: true,
                now: now,
                agentIsProcessing: false,
                signals: [context, diagnosticSignal]
            )
        )

        XCTAssertEqual(result.tip?.id, diagnosticSignal.id)
        XCTAssertNil(result.suppressionReason)
    }

    func testLowConfidenceAndNoSignalNoiseStaySilent() {
        let lowConfidence = AmbientAdvisorSignal(
            id: "noise",
            title: "Noise",
            message: "Unsaved file exists.",
            actionTitle: "Open",
            action: .openProblemsPanel,
            source: "test",
            confidence: 0.5,
            priority: 10
        )

        let below = AmbientAdvisorEvaluator.evaluate(
            AmbientAdvisorEvaluationInput(
                enabled: true,
                now: now,
                agentIsProcessing: false,
                signals: [lowConfidence]
            )
        )
        XCTAssertNil(below.tip)
        XCTAssertEqual(below.suppressionReason, .belowConfidenceThreshold)

        let empty = AmbientAdvisorEvaluator.evaluate(
            AmbientAdvisorEvaluationInput(
                enabled: true,
                now: now,
                agentIsProcessing: false,
                signals: []
            )
        )
        XCTAssertNil(empty.tip)
        XCTAssertEqual(empty.suppressionReason, .noGroundedSignal)
    }

    func testSignalFactoryUsesGroundedDiagnosticsAndContextReadiness() {
        let signals = AmbientAdvisorSignals.make(
            contextReadiness: staleReadiness,
            diagnosticErrorCount: 1,
            diagnosticWarningCount: 0,
            activeFilePath: "/tmp/App.swift"
        )

        XCTAssertTrue(signals.contains { $0.id == "editor.diagnostics.errors" })
        XCTAssertTrue(signals.contains { $0.id == "context.readiness.refresh" })
        XCTAssertTrue(signals.allSatisfy { $0.confidence >= 0.9 })
    }

    func testOfflineEvalPrecisionNoiseAndLatency() {
        let cases = [
            AmbientAdvisorEvalCase(
                id: "diagnostic",
                input: input(signals: [diagnosticSignal]),
                expectedTipID: "editor.diagnostics.errors"
            ),
            AmbientAdvisorEvalCase(
                id: "stale-context",
                input: input(signals: AmbientAdvisorSignals.make(
                    contextReadiness: staleReadiness,
                    diagnosticErrorCount: 0,
                    diagnosticWarningCount: 0,
                    activeFilePath: nil
                )),
                expectedTipID: "context.readiness.refresh"
            ),
            AmbientAdvisorEvalCase(
                id: "no-signal-noise",
                input: input(signals: []),
                expectedTipID: nil
            ),
            AmbientAdvisorEvalCase(
                id: "low-confidence-noise",
                input: input(signals: [
                    AmbientAdvisorSignal(
                        id: "editor.unsaved",
                        title: "Unsaved files",
                        message: "One file is unsaved.",
                        actionTitle: "Open",
                        action: .openProblemsPanel,
                        source: "test",
                        confidence: 0.4,
                        priority: 1
                    )
                ]),
                expectedTipID: nil
            ),
            AmbientAdvisorEvalCase(
                id: "typing-noise",
                input: AmbientAdvisorEvaluationInput(
                    enabled: true,
                    now: now,
                    agentIsProcessing: false,
                    lastUserActivityAt: now.addingTimeInterval(-1),
                    signals: [diagnosticSignal]
                ),
                expectedTipID: nil
            )
        ]

        let summary = AmbientAdvisorOfflineEvaluator.evaluate(cases: cases)

        XCTAssertEqual(summary.correct, cases.count)
        XCTAssertEqual(summary.falsePositive, 0)
        XCTAssertEqual(summary.falseNegative, 0)
        XCTAssertEqual(summary.wrongTip, 0)
        XCTAssertEqual(summary.precisionAt1, 1)
        XCTAssertEqual(summary.silenceAccuracy, 1)
        XCTAssertLessThan(summary.maxLatencyMs, 50)
    }

    func testMetricsRates() {
        let snapshot = AmbientAdvisorMetricsSnapshot(
            shownCount: 4,
            acceptedCount: 1,
            dismissedCount: 2,
            manualDisableCount: 1
        )

        XCTAssertEqual(snapshot.acceptRate, 0.25)
        XCTAssertEqual(snapshot.dismissRate, 0.5)
        XCTAssertEqual(snapshot.manualDisableRate, 0.25)
    }

    private var diagnosticSignal: AmbientAdvisorSignal {
        AmbientAdvisorSignals.make(
            contextReadiness: nil,
            diagnosticErrorCount: 2,
            diagnosticWarningCount: 0,
            activeFilePath: "/tmp/App.swift"
        )[0]
    }

    private func input(signals: [AmbientAdvisorSignal]) -> AmbientAdvisorEvaluationInput {
        AmbientAdvisorEvaluationInput(
            enabled: true,
            now: now,
            agentIsProcessing: false,
            signals: signals
        )
    }

    private var staleReadiness: ProjectContextReadiness {
        ProjectContextReadiness(
            capturedAt: now,
            projectRoot: "/tmp/project",
            intake: ProjectIntakeStatus(
                hasScanResult: true,
                fileCount: 10,
                symbolCount: 5,
                metadataEntryCount: 2,
                metadataReadyState: "enriched",
                metadataStaleCount: 1,
                hasTier2Metadata: true,
                enrichmentFailureCount: 0,
                contextDigestCount: 1,
                freshContextDigestCount: 0,
                staleContextDigestCount: 1,
                skillCount: 1,
                templateCount: 1,
                templateVersion: 1,
                templatesReady: true
            ),
            executionReadiness: "ready_with_gaps",
            ready: false,
            components: [
                ProjectContextReadinessComponent(
                    id: "llm_enrichment",
                    title: "LLM enrichment",
                    state: "stale",
                    summary: "stale",
                    count: 1,
                    stale: true,
                    gaps: ["Metadata is older than the latest deterministic scan."]
                )
            ],
            gaps: ["Metadata is older than the latest deterministic scan."],
            staleComponents: ["LLM enrichment"],
            contextDigestDrift: ContextDigestDriftInventory(
                records: [
                    ContextDigestClaimDriftRecord(
                        id: "drift-1",
                        artifactID: "digest-1",
                        artifactFile: "Sources.md",
                        artifactTitle: "Sources",
                        directory: "Sources",
                        relativePath: "Sources/App.swift",
                        state: "stale",
                        reason: "structure_hash_changed",
                        storedStructureHash: "a",
                        currentStructureHash: "b",
                        storedContentHash: nil,
                        currentContentHash: nil,
                        tokenCount: 100,
                        generatedAt: now
                    )
                ],
                currentClaimCount: 1,
                totalClaimCount: 1
            )
        )
    }
}
