//
//  ReadinessCauseVocabularyTests.swift
//  BurinCoreTests
//
//  The pre-turn readiness gate and the headless first-run gauntlet look at the
//  same two validators and must name what they find identically. They reach
//  opposite verdicts on purpose — the gate fails open so it cannot block every
//  turn on its own confusion, the preflight fails loud so an unread verdict is
//  never reported as a whole projection — but a shared failure must not have
//  two names.
//
//  `ReadinessCause`'s docstring says renaming one of these tokens is a breaking
//  change. These tests are what makes that true instead of hopeful.
//

import XCTest
@testable import BurinCore

final class ReadinessCauseVocabularyTests: XCTestCase {

    /// The failures both surfaces can report, and the single wire token each
    /// one must carry on either side.
    private static let sharedVocabulary: [(ReadinessCause, FirstRunGauntletCause)] = [
        (.materializedPackagesTorn, .materializedPackagesTorn),
        (.pipelineTreeTorn, .pipelineTreeTorn),
        (.entryPipelineUnresolved, .entryPipelineUnresolved)
    ]

    /// The compiler now owns the mapping; this pins that the table above and
    /// the mapping agree, so the tests cannot drift from the code they guard.
    func testTheDeclaredTableMatchesTheCompilerEnforcedMapping() {
        for (readiness, expected) in Self.sharedVocabulary {
            XCTAssertEqual(
                FirstRunGauntletCause(readinessCause: readiness),
                expected,
                "the mapping disagrees with this test's table for \(readiness.rawValue)"
            )
        }
    }

    /// Every readiness cause must have been considered by the preflight, even
    /// if the considered answer was "this is not my question". A nil that
    /// nobody chose is the gap the mapping exists to prevent.
    func testEveryReadinessCauseIsEitherMappedOrDeliberatelyUnmapped() {
        let deliberatelyUnmapped: Set<ReadinessCause> = [
            .modelSupplyUnavailable,
            .workspaceTrustNotGranted,
            .providerCatalogUnavailable
        ]
        for cause in ReadinessCause.allCases {
            let mapped = FirstRunGauntletCause(readinessCause: cause)
            if deliberatelyUnmapped.contains(cause) {
                XCTAssertNil(mapped, "\(cause.rawValue) is declared out of the preflight's scope")
            } else {
                XCTAssertNotNil(
                    mapped,
                    "\(cause.rawValue) has no preflight equivalent and is not declared unmapped"
                )
            }
        }
    }

    // MARK: - The preflight's half of the policy split

    /// The row this test exists for. `harn check` exits non-zero for reasons
    /// that are not a torn tree, and the one measured in the wild is a
    /// capability complaint: `HARN-CAP-005`, which `AgentRuntimeReadiness`
    /// already pins as `.inconclusive` rather than `.torn`.
    ///
    /// The preflight must not undo that. Reporting it as a tear would send an
    /// operator to re-run setup for a problem setup does not fix — and the
    /// gauntlet's old copy of this check, which called any non-zero exit a
    /// tear, would have done exactly that.
    func testACapabilityComplaintIsNeverReportedAsATornTree() {
        let capabilityComplaint = AgentRuntimeReadiness.classifyPipelineCheck(
            exitCode: 1,
            output: """
                error[HARN-CAP-005]: preflight: unknown host capability/operation \
                'agent.request_planner_question'
                """
        )
        XCTAssertNotEqual(
            capabilityComplaint,
            .torn(diagnostic: nil),
            "the shared classifier must not call a capability complaint a tear"
        )
        XCTAssertEqual(
            FirstRunGauntlet.preflightCause(for: capabilityComplaint),
            .validatorVerdictUnreadable,
            "the preflight must report a capability complaint as an unreadable verdict, not a tear"
        )
    }

    /// Both surfaces read the same verdicts; only the consequence differs. This
    /// pins the preflight's side of that split so it cannot quietly become
    /// fail-open like the turn gate.
    func testThePreflightFailsOnEveryVerdictTheTurnGateLetsThrough() {
        typealias Tree = AgentRuntimeReadiness.PipelineTreeResult
        typealias Doctor = AgentRuntimeReadiness.DoctorResult

        XCTAssertNil(FirstRunGauntlet.preflightCause(for: Tree.intact))
        XCTAssertEqual(
            FirstRunGauntlet.preflightCause(for: Tree.torn(diagnostic: "x")),
            .pipelineTreeTorn
        )
        XCTAssertEqual(
            FirstRunGauntlet.preflightCause(for: Tree.runtimeMissing),
            .harnBinaryNotFound
        )
        XCTAssertEqual(
            FirstRunGauntlet.preflightCause(for: Tree.inconclusive("version skew")),
            .validatorVerdictUnreadable,
            "the turn gate maps this to .ok; a preflight must not"
        )

        XCTAssertNil(FirstRunGauntlet.preflightCause(for: Doctor.healthy))
        XCTAssertEqual(
            FirstRunGauntlet.preflightCause(for: Doctor.unhealthy(diagnostic: "x")),
            .materializedPackagesTorn
        )
        XCTAssertEqual(
            FirstRunGauntlet.preflightCause(for: Doctor.runtimeMissing),
            .harnBinaryNotFound
        )
        XCTAssertEqual(
            FirstRunGauntlet.preflightCause(for: Doctor.inconclusive("x")),
            .validatorVerdictUnreadable
        )
    }

    func testSharedFailuresCarryTheSameWireToken() {
        for (readiness, gauntlet) in Self.sharedVocabulary {
            XCTAssertEqual(
                readiness.rawValue,
                gauntlet.rawValue,
                "ReadinessCause.\(readiness) and FirstRunGauntletCause.\(gauntlet) name the same "
                    + "failure and must serialize identically"
            )
        }
    }

    /// The direction that actually catches a rename: every shared token must
    /// still resolve to a case on the other side. A one-sided rename leaves
    /// both enums individually valid and the pair silently divergent.
    func testEveryReadinessTokenStillResolvesOnTheGauntletSide() {
        for (readiness, expected) in Self.sharedVocabulary {
            XCTAssertEqual(
                FirstRunGauntletCause(rawValue: readiness.rawValue),
                expected,
                "\(readiness.rawValue) no longer resolves to a first-run gauntlet cause"
            )
        }
    }

    func testEveryGauntletTokenStillResolvesOnTheReadinessSide() {
        for (expected, gauntlet) in Self.sharedVocabulary {
            XCTAssertEqual(
                ReadinessCause(rawValue: gauntlet.rawValue),
                expected,
                "\(gauntlet.rawValue) no longer resolves to a readiness cause"
            )
        }
    }

    /// A token that exists on both sides but is absent from the table above is
    /// an unreviewed collision: two surfaces would emit the same wire value
    /// without anyone having decided they mean the same thing.
    func testNoUndeclaredTokenCollisionsExist() {
        let declared = Set(Self.sharedVocabulary.map(\.0.rawValue))
        let gauntletTokens = Set(FirstRunGauntletCause.allCases.map(\.rawValue))
        let collisions = ReadinessCause.allCases
            .map(\.rawValue)
            .filter { gauntletTokens.contains($0) && !declared.contains($0) }
        XCTAssertEqual(
            collisions.sorted(),
            [],
            "these tokens exist on both surfaces but are not declared as shared; either add them "
                + "to sharedVocabulary after confirming they denote the same failure, or rename one"
        )
    }

    /// The causes each surface owns alone must stay unshared. If one of these
    /// ever appears on the other side, the split above is no longer the whole
    /// story and this test should be updated deliberately.
    func testSurfaceOwnedCausesStayUnshared() {
        let gauntletTokens = Set(FirstRunGauntletCause.allCases.map(\.rawValue))
        for cause in [
            ReadinessCause.modelSupplyUnavailable,
            .agentRuntimeNotInstalled,
            .workspaceTrustNotGranted,
            .providerCatalogUnavailable
        ] {
            XCTAssertFalse(
                gauntletTokens.contains(cause.rawValue),
                "\(cause.rawValue) is readiness-owned; the gauntlet reports these conditions "
                    + "through its own more specific causes"
            )
        }
    }
}
