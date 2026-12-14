//
//  BurinSessionReadinessTests.swift
//  BurinAppTests
//

import XCTest
import Combine
@testable import BurinCore
@testable import BurinApp

final class BurinSessionReadinessTests: XCTestCase {
    private actor MutableModelCheck: ReadinessCheck {
        nonisolated let id = ReadinessCheckID.modelAccess
        var outcome: ReadinessOutcome = .blocked(ReadinessBlocker(
            cause: .modelSupplyUnavailable, summary: "Key missing.", remedy: "Add a key."
        ))

        func evaluate() async -> ReadinessOutcome { outcome }
        func makeAvailable() { outcome = .ok }
    }

    @MainActor
    func testAccessChangeClearsThePublishedBlockerWithoutSendingATurn() async {
        let changes = PassthroughSubject<Void, Never>()
        let check = MutableModelCheck()
        let readiness = BurinSessionReadiness(
            defaultChecks: [check], changeEvents: changes.eraseToAnyPublisher()
        )
        let initial = await readiness.refresh()
        XCTAssertEqual(initial.blockers.count, 1)
        let recovered = expectation(description: "Readiness clears after access changes")
        let subscription = readiness.$report.dropFirst().sink { report in
            if report.blockers.isEmpty { recovered.fulfill() }
        }
        await check.makeAvailable()
        changes.send(())
        await fulfillment(of: [recovered], timeout: 2)
        withExtendedLifetime(subscription) {}
        XCTAssertTrue(readiness.report.blockers.isEmpty)
    }

    private struct StubCheck: ReadinessCheck {
        let id: ReadinessCheckID
        let outcome: ReadinessOutcome

        func evaluate() async -> ReadinessOutcome { outcome }
    }

    @MainActor
    func testProjectOpenRegistersTheWorkspaceTrustCheckAndTrustedRetryClearsIt() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-session-readiness-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WorkspaceTrustStore(filePath: root.appendingPathComponent("trust.json").path)
        let readiness = BurinSessionReadiness(
            defaultChecks: [],
            workspaceTrustStore: store
        )

        let opened = await readiness.refresh(projectRoot: root.path)

        XCTAssertEqual(opened.findings.map(\.check), [.workspaceTrust])
        XCTAssertEqual(opened.advisories.first?.outcome.advisory?.cause, .workspaceTrustNotGranted)
        XCTAssertNil(opened.blockingMessage, "the first read-only turn must remain available")

        store.setTrustLevel(.trusted, forProjectRoot: root.path)
        let retried = await readiness.refresh()

        XCTAssertEqual(retried.findings.map(\.check), [.workspaceTrust])
        XCTAssertEqual(retried.findings.first?.outcome, .ok)
    }

    @MainActor
    func testFixtureBackedTurnSkipsOnlyLiveModelSupplyReadiness() async {
        let runtimeBlocker = ReadinessBlocker(
            cause: .agentRuntimeNotInstalled,
            summary: "Runtime unavailable.",
            remedy: "Install it."
        )
        let modelBlocker = ReadinessBlocker(
            cause: .modelSupplyUnavailable,
            summary: "Model unavailable.",
            remedy: "Configure it."
        )
        let readiness = BurinSessionReadiness(defaultChecks: [
            StubCheck(id: .agentRuntime, outcome: .blocked(runtimeBlocker)),
            StubCheck(id: .modelAccess, outcome: .blocked(modelBlocker))
        ])

        let fixtureReport = await readiness.refresh(modelSource: .fixture)
        XCTAssertEqual(fixtureReport.findings.map(\.check), [.agentRuntime])
        XCTAssertEqual(fixtureReport.blockingMessage, runtimeBlocker.message)

        let liveReport = await readiness.refresh(modelSource: .liveProvider)
        XCTAssertEqual(liveReport.findings.map(\.check), [.agentRuntime, .modelAccess])
        XCTAssertEqual(liveReport.blockers.count, 2)
    }
}
