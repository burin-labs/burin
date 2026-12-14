import XCTest
@testable import BurinCore

final class DashboardTriageTests: XCTestCase {
    func testTriageMetadataRoundTripsThroughSnapshot() throws {
        let fixture = try makeFixture()
        let store = try DashboardStore(projectRoot: fixture.workspace.path)
        let section = DashboardSection(
            id: "today",
            title: "Today",
            cards: [triageCard()],
            createdAt: triageDate(0),
            updatedAt: triageDate(2)
        )
        let document = DashboardDocument(
            id: "home",
            sections: [section],
            createdAt: triageDate(0),
            updatedAt: triageDate(2)
        )

        let saved = try store.replaceDocument(
            document,
            actor: DashboardEventActor(kind: .system, id: "test"),
            occurredAt: triageDate(2),
            eventID: "event-1"
        )
        let reloaded = try DashboardStore(projectRoot: fixture.workspace.path).load()
        let inbox = try XCTUnwrap(inboxDetails(in: singleCard(in: reloaded.document)))
        let triage = try XCTUnwrap(inbox.triage)

        XCTAssertEqual(reloaded.document, saved)
        XCTAssertEqual(triage.itemKind, .pullRequest)
        XCTAssertEqual(triage.evidenceRefs.single?.id, "pr-42")
        XCTAssertEqual(triage.reviewerSuggestions, ["reviewer-a"])
        XCTAssertEqual(triage.labelSuggestions, ["area:ai-llm"])
        XCTAssertEqual(triage.driftProposal?.requiresApproval, true)
        XCTAssertEqual(triage.metrics?.modelTier, "value")
        XCTAssertEqual(triage.metrics?.costPerItemUSD, 0.002)
    }

    func testTriageDriftProposalDecodeRequiresApproval() throws {
        let json = """
        {
          "kind": "close_stale",
          "title": "Close stale issue",
          "proposed_action": "Close the issue",
          "requires_approval": false
        }
        """

        let proposal = try JSONDecoder().decode(
            DashboardTriageDriftProposal.self,
            from: Data(json.utf8)
        )

        XCTAssertEqual(proposal.kind, .closeStale)
        XCTAssertEqual(proposal.requiresApproval, true)
    }

    func testDashboardHostImportsHarnTriageFeedRows() throws {
        let fixture = try makeFixture()
        let service = dashboardService(projectRoot: fixture.workspace.path)

        let result = service.invoke(
            operation: "import_triage_feed",
            params: .object(["feed": harnTriageFeed()])
        )
        XCTAssertEqual(result.objectValue?["ok"]?.boolValue, true)
        XCTAssertEqual(result.objectValue?["imported_count"]?.doubleValue, 1.0)

        let card = try loadSingleStartCard(projectRoot: fixture.workspace.path)
        let inbox = try XCTUnwrap(inboxDetails(in: card))
        let triage = try XCTUnwrap(inbox.triage)
        XCTAssertEqual(card.id, "triage-triage-github-pr1516")
        XCTAssertEqual(inbox.source, .github)
        XCTAssertEqual(inbox.priority, .high)
        XCTAssertEqual(inbox.proposedActions.map(\.kind), [.open, .convertToTask])
        XCTAssertEqual(inbox.relatedRefs.single?.kind, .receipt)
        XCTAssertEqual(triage.itemKind, .pullRequest)
        XCTAssertEqual(triage.evidenceRefs.map(\.kind), [.pullRequest, .receipt])
        XCTAssertEqual(triage.reviewerSuggestions, ["routing-owner"])
        XCTAssertEqual(triage.labelSuggestions, ["area:ai-llm", "risk:medium"])
        XCTAssertEqual(triage.driftProposal?.requiresApproval, true)
        XCTAssertEqual(triage.metrics?.modelTier, "value")
        XCTAssertEqual(triage.metrics?.costPerItemUSD, 0.003)
        XCTAssertFalse(triage.needsReview)
    }

    func testDashboardHostImportsValueModelTriageAcceptanceFixture() throws {
        let fixture = try makeFixture()
        let service = dashboardService(projectRoot: fixture.workspace.path)

        let result = service.invoke(
            operation: "import_triage_feed",
            params: .object(["feed": try loadTriageFixture(named: "value-model-feed")])
        )

        XCTAssertEqual(result.objectValue?["ok"]?.boolValue, true)
        XCTAssertEqual(result.objectValue?["imported_count"]?.doubleValue, 3.0)

        let cards = try loadStartCards(projectRoot: fixture.workspace.path)
        XCTAssertEqual(cards.count, 3)

        let pullRequest = try XCTUnwrap(cards.first { $0.id == "triage-triage-github-pr3097" })
        let pullRequestInbox = try XCTUnwrap(inboxDetails(in: pullRequest))
        let pullRequestTriage = try XCTUnwrap(pullRequestInbox.triage)
        XCTAssertEqual(pullRequestInbox.source, .github)
        XCTAssertEqual(pullRequestTriage.itemKind, .pullRequest)
        XCTAssertEqual(pullRequestTriage.evidenceRefs.map(\.kind), [.pullRequest, .commit, .receipt])
        XCTAssertEqual(pullRequestTriage.driftProposal?.kind, .updateLabels)
        XCTAssertEqual(pullRequestTriage.metrics?.modelTier, "value")
        XCTAssertEqual(pullRequestTriage.metrics?.escalated, false)
        XCTAssertFalse(pullRequestTriage.needsReview)

        let staleIssue = try XCTUnwrap(cards.first { $0.id == "triage-triage-linear-bur-1516" })
        let staleIssueInbox = try XCTUnwrap(inboxDetails(in: staleIssue))
        let staleIssueTriage = try XCTUnwrap(staleIssueInbox.triage)
        XCTAssertEqual(staleIssueInbox.source, .linear)
        XCTAssertEqual(staleIssue.sourceLinks.single?.kind, .linear)
        XCTAssertEqual(staleIssue.sourceLinks.single?.label, "Linear issue")
        XCTAssertEqual(staleIssueTriage.itemKind, .issue)
        XCTAssertEqual(staleIssueTriage.evidenceRefs.map(\.kind), [.issue, .pullRequest])
        XCTAssertEqual(staleIssueTriage.driftProposal?.kind, .closeStale)
        XCTAssertEqual(staleIssueTriage.driftProposal?.requiresApproval, true)
        XCTAssertEqual(staleIssueTriage.metrics?.costPerItemUSD, 0.002)
        XCTAssertFalse(staleIssueTriage.needsReview)

        let hardCase = try XCTUnwrap(cards.first { $0.id == "triage-triage-github-issue1516-hardcase" })
        let hardCaseTriage = try XCTUnwrap(inboxDetails(in: hardCase)?.triage)
        XCTAssertEqual(hardCaseTriage.itemKind, .issue)
        XCTAssertEqual(hardCaseTriage.driftProposal?.kind, .trackerMismatch)
        XCTAssertEqual(hardCaseTriage.metrics?.escalated, true)
        XCTAssertEqual(
            hardCaseTriage.metrics?.escalationReason,
            "conflicting issue acceptance and linked PR state"
        )
        XCTAssertEqual(hardCaseTriage.verifierStatus, "needs_review")
        XCTAssertTrue(hardCaseTriage.needsReview)
    }

    func testDashboardHostMarksSourceOnlyTriageAsNeedsReview() throws {
        let fixture = try makeFixture()
        let service = dashboardService(projectRoot: fixture.workspace.path)

        let result = service.invoke(
            operation: "import_triage_feed",
            params: .object(["feed": sourceOnlyIssueFeed()])
        )
        XCTAssertEqual(result.objectValue?["ok"]?.boolValue, true)

        let triage = try XCTUnwrap(inboxDetails(in: loadSingleStartCard(
            projectRoot: fixture.workspace.path
        ))?.triage)
        XCTAssertEqual(triage.itemKind, .issue)
        XCTAssertEqual(triage.evidenceRefs.single?.kind, .issue)
        XCTAssertTrue(triage.needsReview)
    }

    private func makeFixture() throws -> (root: URL, workspace: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-dashboard-triage-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (root, workspace)
    }
}

private func dashboardService(projectRoot: String) -> DashboardHostService {
    DashboardHostService(
        projectRoot: projectRoot,
        clock: { triageDate(10) },
        idGenerator: { "generated-id" }
    )
}

private func loadSingleStartCard(projectRoot: String) throws -> DashboardCard {
    try XCTUnwrap(loadStartCards(projectRoot: projectRoot).single)
}

private func loadStartCards(projectRoot: String) throws -> [DashboardCard] {
    let loaded = try DashboardStore(projectRoot: projectRoot).load()
    return try XCTUnwrap(loaded.document?
        .sections
        .first { $0.id == DashboardDefaults.startSectionID }?
        .cards)
}

private func loadTriageFixture(named name: String) throws -> ACPValue {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/DashboardTriage/\(name).json")
    let data = try Data(contentsOf: url)
    let object = try JSONSerialization.jsonObject(with: data)
    return try XCTUnwrap(ACPValue(jsonObject: object))
}

private func singleCard(in document: DashboardDocument?) -> DashboardCard? {
    document?.sections.single?.cards.single
}

private func triageCard() -> DashboardCard {
    DashboardCard(
        id: "inbox",
        createdAt: triageDate(0),
        updatedAt: triageDate(1),
        provenance: DashboardProvenance(source: .agent, actorID: "test-agent"),
        content: .inbox(InboxCard(
            source: .github,
            feedOrigin: .localHarn,
            priority: .high,
            summary: "PR #42 needs routing review.",
            triage: triageMetadata(),
            state: .new
        ))
    )
}

private func triageMetadata() -> DashboardTriageMetadata {
    DashboardTriageMetadata(
        itemKind: .pullRequest,
        evidenceRefs: [
            DashboardTriageEvidenceRef(
                id: "pr-42",
                kind: .pullRequest,
                label: "PR #42",
                url: "https://github.com/example-org/example-repo/pull/42"
            )
        ],
        reviewerSuggestions: ["reviewer-a"],
        labelSuggestions: ["area:ai-llm"],
        driftProposal: DashboardTriageDriftProposal(
            kind: .updateLabels,
            title: "Update labels",
            proposedAction: "Add area:ai-llm",
            evidenceRefIDs: ["pr-42"]
        ),
        metrics: DashboardTriageMetrics(
            modelTier: "value",
            costPerItemUSD: 0.002,
            escalationRate: 0.25,
            acceptanceRate: 0.75,
            overrideRate: 0.1
        ),
        needsReview: false
    )
}

private func harnTriageFeed() -> ACPValue {
    .object(["events": .array([harnTriageEvent()])])
}

private func harnTriageEvent() -> ACPValue {
    .object([
        "source_provider": .string("github"),
        "source_url": .string("https://github.com/example-org/example-repo/pull/1516"),
        "receipt_refs": .array([
            .object([
                "kind": .string("receipt"),
                "id": .string("receipt-1516"),
                "url": .string("https://harn.test/receipts/1516")
            ])
        ]),
        "envelope": harnTriageEnvelope()
    ])
}

private func harnTriageEnvelope() -> ACPValue {
    .object([
        "schema": .string("harn.triage_event.v1"),
        "provider": .string("github"),
        "source_kind": .string("pull_request"),
        "source_url": .string("https://github.com/example-org/example-repo/pull/1516"),
        "dedupe_key": .string("triage:github:pr1516"),
        "summary": .string("PR #1516 needs routing review."),
        "why_it_matters": .string("It changes value-model triage routing."),
        "proposed_action": .string("Ask routing-owner to review and add labels."),
        "priority": .string("p1"),
        "confidence": .double(0.82),
        "action_intents": harnActionIntents(),
        "triage": harnTriageMetadata()
    ])
}

private func harnActionIntents() -> ACPValue {
    .array([
        .object([
            "kind": .string("open_source"),
            "label": .string("Open PR"),
            "effect": .string("navigation"),
            "requires_approval": .bool(false)
        ]),
        .object([
            "kind": .string("convert_to_task"),
            "label": .string("Convert to task"),
            "effect": .string("host_task_write"),
            "requires_approval": .bool(true)
        ])
    ])
}

private func harnTriageMetadata() -> ACPValue {
    .object([
        "item_kind": .string("pull_request"),
        "suggested_reviewers": .array([.string("routing-owner")]),
        "suggested_labels": .array([.string("area:ai-llm"), .string("risk:medium")]),
        "evidence_refs": .array([
            .object([
                "id": .string("pr-1516"),
                "kind": .string("pull_request"),
                "label": .string("PR #1516"),
                "url": .string("https://github.com/example-org/example-repo/pull/1516")
            ])
        ]),
        "drift_proposal": .object([
            "kind": .string("update_labels"),
            "title": .string("Update PR labels"),
            "proposed_action": .string("Add area:ai-llm and risk:medium"),
            "requires_approval": .bool(false)
        ]),
        "metrics": .object([
            "model_tier": .string("value"),
            "cost_per_item_usd": .double(0.003),
            "escalation_rate": .double(0.2),
            "acceptance_rate": .double(0.7),
            "override_rate": .double(0.1)
        ])
    ])
}

private func sourceOnlyIssueFeed() -> ACPValue {
    .object([
        "schema": .string("harn.triage_event.v1"),
        "provider": .string("github"),
        "source_kind": .string("issue"),
        "source_url": .string("https://github.com/example-org/example-repo/issues/1516"),
        "dedupe_key": .string("triage:github:issue1516"),
        "summary": .string("Issue #1516 needs grooming."),
        "proposed_action": .string("Review issue labels.")
    ])
}

private func inboxDetails(in card: DashboardCard?) -> InboxCard? {
    guard case .inbox(let inbox) = card?.content else { return nil }
    return inbox
}

private func triageDate(_ offset: TimeInterval) -> Date {
    Date(timeIntervalSince1970: 1_800_000_000 + offset)
}

private extension Array {
    var single: Element? {
        count == 1 ? self[0] : nil
    }
}
