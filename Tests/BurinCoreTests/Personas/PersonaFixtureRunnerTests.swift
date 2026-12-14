//
//  PersonaFixtureRunnerTests.swift
//  BurinCoreTests
//
//  Covers the local-fixture-run path: locating the named fixture, executing
//  through a stub executor, extracting handoffs, and applying the manifest's
//  redact-paths to the receipt.
//

import XCTest
@testable import BurinCore

final class PersonaFixtureRunnerTests: XCTestCase {

    func testRunFixtureSurfacesHandoffsAndRedactsReceipt() async throws {
        let manifest = Self.manifest(
            handoffs: [PersonaHandoff(name: "merge_receipt", description: "Receipt")],
            redactPaths: ["merge_captain.auth.token"],
            fixtures: [
                PersonaFixture(name: "smoke", description: "smoke", payload: .dict([
                    "merge_captain": .dict([
                        "repo": .string("example/repo"),
                        "auth": .dict(["token": .string("ghp_REDACT_ME")])
                    ])
                ]))
            ]
        )
        let executor = StubPersonaPipelineExecutor { _, input, _ in
            PersonaPipelineRunRecord(
                status: "completed",
                visibleText: "ok",
                metadata: .dict([
                    "merge_captain": input.asDict?["merge_captain"] ?? .nilValue,
                    "handoffs": .dict([
                        "merge_receipt": .dict(["status": .string("merged")])
                    ])
                ]),
                transcript: [PersonaTranscriptLine(kind: .complete, text: "done")],
                costUSD: 0.42,
                tokensIn: 1000,
                tokensOut: 200,
                startedAt: Date(),
                endedAt: Date()
            )
        }
        let runner = PersonaFixtureRunner(executor: executor)
        let result = try await runner.run(manifest: manifest, fixtureNamed: "smoke")

        XCTAssertEqual(result.status, "completed")
        XCTAssertEqual(result.actualCostCents, 42)
        XCTAssertEqual(result.handoffs.count, 1)
        XCTAssertEqual(result.handoffs.first?.name, "merge_receipt")

        // Redaction must replace the leaf at merge_captain.auth.token.
        guard case .dict(let receipt) = result.receipt,
              case .dict(let merge) = receipt["merge_captain"],
              case .dict(let auth) = merge["auth"] else {
            return XCTFail("Receipt structure missing")
        }
        XCTAssertEqual(auth["token"], .string("[redacted]"), "Redacted path leaf must be `[redacted]`")
    }

    func testRunFixtureMissingNameThrows() async throws {
        let manifest = Self.manifest(handoffs: [], redactPaths: [], fixtures: [])
        let executor = StubPersonaPipelineExecutor { _, _, _ in
            PersonaPipelineRunRecord(
                status: "completed", visibleText: "", metadata: .nilValue,
                transcript: [], costUSD: nil, tokensIn: nil, tokensOut: nil,
                startedAt: Date(), endedAt: Date()
            )
        }
        let runner = PersonaFixtureRunner(executor: executor)
        do {
            _ = try await runner.run(manifest: manifest, fixtureNamed: "missing")
            XCTFail("Expected fixtureNotFound")
        } catch let error as PersonaFixtureRunError {
            XCTAssertEqual(error, .fixtureNotFound("missing"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testRedactionWildcardSegmentRedactsListEntries() {
        let executor = StubPersonaPipelineExecutor { _, _, _ in
            PersonaPipelineRunRecord(
                status: "ok", visibleText: "", metadata: .nilValue,
                transcript: [], costUSD: nil, tokensIn: nil, tokensOut: nil,
                startedAt: Date(), endedAt: Date()
            )
        }
        let runner = PersonaFixtureRunner(executor: executor)
        let value: HarnValue = .dict([
            "merge_captain": .dict([
                "events": .dict([
                    "0": .dict(["token": .string("a")]),
                    "1": .dict(["token": .string("b")])
                ])
            ])
        ])
        let redacted = runner.applyRedaction(to: value, paths: ["merge_captain.events.*.token"])
        guard case .dict(let top) = redacted,
              case .dict(let merge) = top["merge_captain"],
              case .dict(let events) = merge["events"] else {
            return XCTFail("structure")
        }
        XCTAssertEqual((events["0"]?.asDict?["token"]), .string("[redacted]"))
        XCTAssertEqual((events["1"]?.asDict?["token"]), .string("[redacted]"))
    }

    func testSyntheticExecutorProducesOneHandoffPerDeclaration() async throws {
        let manifest = Self.manifest(
            handoffs: [
                PersonaHandoff(name: "review_snapshot", description: "snap"),
                PersonaHandoff(name: "blocked_tickets", description: "blocked")
            ],
            redactPaths: [],
            fixtures: [PersonaFixture(name: "demo", description: "demo", payload: .dict([:]))]
        )
        let runner = PersonaFixtureRunner(executor: SyntheticPersonaPipelineExecutor())
        let result = try await runner.run(manifest: manifest, fixtureNamed: "demo")
        let names = Set(result.handoffs.map { $0.name })
        XCTAssertEqual(names, ["review_snapshot", "blocked_tickets"])
    }

    // MARK: - Helpers

    private static func manifest(
        handoffs: [PersonaHandoff],
        redactPaths: [String],
        fixtures: [PersonaFixture]
    ) -> PersonaManifest {
        PersonaManifest(
            id: "merge_captain",
            name: "Merge Captain",
            description: "Test",
            version: "1.0.0",
            iconName: "arrow.triangle.merge",
            pipeline: "harn-persona://merge_captain",
            autonomy: .edit,
            sideEffect: .external,
            riskyCapabilities: ["gh pr merge"],
            triggers: [PersonaTrigger(kind: .manual, label: "Manual")],
            tools: ["github", "ci"],
            budgets: PersonaBudgets(maxTurns: 10, maxTokens: 50000, maxUSD: 1.0),
            modelPolicy: PersonaModelPolicy(preferred: "claude-haiku-4-5-20251001"),
            handoffs: handoffs,
            contextPacks: [],
            evals: [],
            receipts: PersonaReceiptPolicy(required: true, redactPaths: redactPaths),
            fixtures: fixtures
        )
    }
}
