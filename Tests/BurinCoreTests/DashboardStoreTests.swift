import XCTest
@testable import BurinCore

final class DashboardStoreTests: XCTestCase {
    func testCreatePatchReloadAndReplayDashboardDocument() throws {
        let fixture = try makeFixture()
        let store = try DashboardStore(projectRoot: fixture.workspace.path)
        let actor = DashboardEventActor(kind: .agent, id: "home-agent")
        let createdAt = date(0)

        let document = DashboardDocument(
            id: "home",
            title: "Burin Home",
            createdAt: createdAt,
            updatedAt: createdAt
        )
        _ = try store.replaceDocument(
            document,
            actor: actor,
            occurredAt: createdAt,
            eventID: "event-1"
        )

        let section = DashboardSection(
            id: "today",
            title: "Today",
            createdAt: date(1),
            updatedAt: date(1)
        )
        _ = try store.record(
            documentID: "home",
            payload: .upsertSection(section),
            actor: actor,
            occurredAt: date(1),
            eventID: "event-2"
        )

        let initialCard = taskCard(status: .todo, updatedAt: date(2))
        _ = try store.record(
            documentID: "home",
            payload: .upsertCard(sectionID: "today", card: initialCard),
            actor: actor,
            occurredAt: date(2),
            eventID: "event-3"
        )

        let patchedCard = taskCard(status: .done, updatedAt: date(3))
        let patched = try store.record(
            documentID: "home",
            payload: .upsertCard(sectionID: "today", card: patchedCard),
            actor: actor,
            occurredAt: date(3),
            eventID: "event-4"
        )

        XCTAssertEqual(patched.lastEventSequence, 4)
        XCTAssertEqual(patched.sections.single?.cards.count, 1)
        XCTAssertEqual(taskStatus(in: patched.sections.single?.cards.single), .done)
        XCTAssertEqual(taskDetails(in: patched.sections.single?.cards.single)?.canvasID, "canvas-123")
        XCTAssertEqual(taskDetails(in: patched.sections.single?.cards.single)?.conversationID, "conversation-1")
        XCTAssertEqual(taskDetails(in: patched.sections.single?.cards.single)?.runIDs, ["run-1"])
        XCTAssertEqual(taskDetails(in: patched.sections.single?.cards.single)?.workflowID, "workflow-1")
        XCTAssertEqual(taskDetails(in: patched.sections.single?.cards.single)?.githubRefs.map(\.kind), [.github, .github])
        XCTAssertEqual(
            taskDetails(in: patched.sections.single?.cards.single)?.widgetRefs.single?.manifestPath,
            "widgets/task/manifest.json"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.dashboardURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.eventLogURL.path))

        let reloaded = try DashboardStore(projectRoot: fixture.workspace.path).load()
        XCTAssertEqual(reloaded.diagnostics, [])
        XCTAssertEqual(reloaded.document, patched)

        let replayed = try DashboardStore(projectRoot: fixture.workspace.path).replay()
        XCTAssertEqual(replayed.diagnostics, [])
        XCTAssertEqual(replayed.document, patched)

        let eventLog = try String(contentsOf: store.eventLogURL, encoding: .utf8)
        XCTAssertEqual(eventLog.split(separator: "\n").count, 4)
    }

    func testAllCardKindsRoundTripThroughSnapshot() throws {
        let fixture = try makeFixture()
        let store = try DashboardStore(projectRoot: fixture.workspace.path)
        let actor = DashboardEventActor(kind: .system, id: "test")
        let section = makeAllCardKindsSection()
        let document = DashboardDocument(
            id: "home",
            sections: [section],
            createdAt: date(0),
            updatedAt: date(2)
        )

        let saved = try store.replaceDocument(
            document,
            actor: actor,
            occurredAt: date(2),
            eventID: "event-1"
        )
        let reloaded = try DashboardStore(projectRoot: fixture.workspace.path).load()

        XCTAssertEqual(reloaded.diagnostics, [])
        XCTAssertEqual(reloaded.document, saved)
        XCTAssertEqual(reloaded.document?.sections.single?.cards.map(\.id), ["job", "inbox", "bulletin", "info"])
        XCTAssertEqual(inboxDetails(in: reloaded.document?.sections.single?.cards[safe: 1])?.feedOrigin, .localHarn)
        XCTAssertEqual(inboxDetails(in: reloaded.document?.sections.single?.cards[safe: 1])?.suggestedAction, "Reply with the proposed owner.")
        XCTAssertEqual(inboxDetails(in: reloaded.document?.sections.single?.cards[safe: 1])?.relatedRefs.count, 2)
    }

    private func makeAllCardKindsSection() -> DashboardSection {
        DashboardSection(
            id: "overview",
            title: "Overview",
            cards: [
                card(id: "job", content: .job(JobCard(
                    title: "Nightly eval",
                    status: .running,
                    jobID: "job-1",
                    harnRunID: "run-2",
                    harnWorkflowID: "workflow-2",
                    startedAt: date(1),
                    lastHeartbeatAt: date(2)
                ))),
                card(id: "inbox", content: .inbox(InboxCard(
                    source: .slack,
                    feedOrigin: .localHarn,
                    priority: .urgent,
                    summary: "Design review needs a reply.",
                    whyItMatters: "The API shape needs approval before the next deploy.",
                    suggestedAction: "Reply with the proposed owner.",
                    confidence: 0.86,
                    proposedActions: [
                        DashboardInboxAction(
                            id: "reply",
                            kind: .reply,
                            title: "Reply",
                            target: DashboardExternalRef(
                                id: "slack-thread",
                                kind: .slack,
                                url: "https://slack.example/thread"
                            )
                        )
                    ],
                    relatedRefs: [
                        DashboardRelatedRef(id: "person-designer", kind: .person, label: "Designer"),
                        DashboardRelatedRef(id: "profile-design", kind: .profile, label: "Design review")
                    ],
                    state: .snoozed,
                    snoozedUntil: date(4)
                ))),
                card(id: "bulletin", content: .bulletin(BulletinCard(
                    title: "Project preference",
                    summary: "Use local models for evals.",
                    reviewedRecords: [
                        DashboardReviewedRecordRef(
                            id: "memory-1",
                            kind: .memory,
                            path: ".burin/agent-context/burin.agent_context.memories.project.jsonl",
                            reviewedAt: date(1)
                        )
                    ]
                ))),
                card(id: "info", content: .info(InfoCard(
                    title: "Release window",
                    body: "Harn release smoke is green.",
                    detailURL: "https://example.com/release"
                )))
            ],
            createdAt: date(0),
            updatedAt: date(2)
        )
    }

    func testCorruptSnapshotFallsBackToEventReplayWithDiagnostic() throws {
        let fixture = try makeFixture()
        let store = try seedStore(in: fixture.workspace)

        try "{not json".write(to: store.dashboardURL, atomically: true, encoding: .utf8)

        let loaded = try DashboardStore(projectRoot: fixture.workspace.path).load()
        XCTAssertEqual(loaded.document?.id, "home")
        XCTAssertEqual(loaded.document?.sections.single?.id, "today")
        XCTAssertTrue(loaded.diagnostics.contains {
            if case .corruptSnapshot = $0 { return true }
            return false
        })
    }

    func testUnsupportedSnapshotVersionFallsBackToEventReplayWithDiagnostic() throws {
        let fixture = try makeFixture()
        let store = try seedStore(in: fixture.workspace)
        let futureSnapshot = """
        {"schema":"burin.home.dashboard","schema_version":99}
        """
        try futureSnapshot.write(to: store.dashboardURL, atomically: true, encoding: .utf8)

        let loaded = try DashboardStore(projectRoot: fixture.workspace.path).load()
        XCTAssertEqual(loaded.document?.id, "home")
        XCTAssertTrue(loaded.diagnostics.contains {
            if case .unsupportedSnapshotVersion(_, 99, DashboardDocument.supportedSchemaVersion) = $0 {
                return true
            }
            return false
        })
    }

    func testCorruptAndUnsupportedEventRecordsAreSkippedWithDiagnostics() throws {
        let fixture = try makeFixture()
        let store = try seedStore(in: fixture.workspace)
        var eventLog = try String(contentsOf: store.eventLogURL, encoding: .utf8)
        eventLog += "{bad json\n"
        eventLog += #"{"schema":"burin.home.dashboard.event","schema_version":99}"# + "\n"
        try eventLog.write(to: store.eventLogURL, atomically: true, encoding: .utf8)

        let replayed = try DashboardStore(projectRoot: fixture.workspace.path).replay()

        XCTAssertEqual(replayed.document?.id, "home")
        XCTAssertEqual(replayed.document?.sections.single?.id, "today")
        XCTAssertTrue(replayed.diagnostics.contains {
            if case .corruptEvent(_, 3, _) = $0 { return true }
            return false
        })
        XCTAssertTrue(replayed.diagnostics.contains {
            if case .unsupportedEventVersion(_, 4, 99, DashboardEvent.supportedSchemaVersion) = $0 {
                return true
            }
            return false
        })
    }

    func testRejectsNonMonotonicEvents() throws {
        let fixture = try makeFixture()
        let store = try seedStore(in: fixture.workspace)
        let event = DashboardEvent(
            id: "event-1-again",
            documentID: "home",
            sequence: 1,
            occurredAt: date(3),
            actor: DashboardEventActor(kind: .agent),
            payload: .upsertSection(DashboardSection(
                id: "later",
                title: "Later",
                createdAt: date(3),
                updatedAt: date(3)
            ))
        )

        XCTAssertThrowsError(try store.apply(event)) { error in
            XCTAssertEqual(error as? DashboardStoreError, .nonMonotonicSequence(event: 1, current: 2))
        }
    }

    func testWidgetManifestPathValidation() throws {
        let fixture = try makeFixture()
        let store = try DashboardStore(projectRoot: fixture.workspace.path)

        XCTAssertEqual(
            try store.widgetManifestURL(widgetID: "tasks_1").path,
            fixture.workspace.appendingPathComponent(".burin/home/widgets/tasks_1/manifest.json").path
        )
        XCTAssertThrowsError(try store.widgetManifestURL(widgetID: "../escape")) { error in
            if case DashboardStoreError.invalidWidgetID = error { return }
            XCTFail("expected invalidWidgetID, got \(error)")
        }
    }

    private func seedStore(in workspace: URL) throws -> DashboardStore {
        let store = try DashboardStore(projectRoot: workspace.path)
        let actor = DashboardEventActor(kind: .agent, id: "seed")
        let document = DashboardDocument(id: "home", createdAt: date(0), updatedAt: date(0))
        _ = try store.replaceDocument(document, actor: actor, occurredAt: date(0), eventID: "event-1")
        _ = try store.record(
            documentID: "home",
            payload: .upsertSection(DashboardSection(
                id: "today",
                title: "Today",
                createdAt: date(1),
                updatedAt: date(1)
            )),
            actor: actor,
            occurredAt: date(1),
            eventID: "event-2"
        )
        return store
    }

    private func taskCard(status: DashboardTaskStatus, updatedAt: Date) -> DashboardCard {
        card(
            id: "task-1",
            updatedAt: updatedAt,
            content: .task(TaskCard(
                title: "Finish dashboard store",
                status: status,
                priority: .high,
                canvasID: "canvas-123",
                conversationID: "conversation-1",
                workflowID: "workflow-1",
                runIDs: ["run-1"],
                githubRefs: [
                    DashboardExternalRef(
                        id: "issue-642",
                        kind: .github,
                        url: "https://github.com/example-org/example-repo/issues/642"
                    ),
                    DashboardExternalRef(
                        id: "pr-999",
                        kind: .github,
                        url: "https://github.com/example-org/example-repo/pull/999"
                    )
                ],
                widgetRefs: [
                    DashboardWidgetRef(
                        id: "task-widget",
                        kind: .native,
                        title: "Task Widget",
                        manifestPath: "widgets/task/manifest.json"
                    )
                ]
            ))
        )
    }

    private func card(
        id: String,
        updatedAt: Date = date(0),
        sourceLinks: [DashboardExternalRef] = [],
        widgetRefs: [DashboardWidgetRef] = [],
        content: DashboardCardContent
    ) -> DashboardCard {
        DashboardCard(
            id: id,
            createdAt: date(0),
            updatedAt: updatedAt,
            provenance: DashboardProvenance(source: .agent, actorID: "test-agent"),
            sourceLinks: sourceLinks,
            widgetRefs: widgetRefs,
            content: content
        )
    }

    private func taskStatus(in card: DashboardCard?) -> DashboardTaskStatus? {
        taskDetails(in: card)?.status
    }

    private func taskDetails(in card: DashboardCard?) -> TaskCard? {
        guard case .task(let task) = card?.content else { return nil }
        return task
    }

    private func inboxDetails(in card: DashboardCard?) -> InboxCard? {
        guard case .inbox(let inbox) = card?.content else { return nil }
        return inbox
    }

    private func makeFixture() throws -> (root: URL, workspace: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-dashboard-store-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (root, workspace)
    }
}

private func date(_ offset: TimeInterval) -> Date {
    Date(timeIntervalSince1970: 1_800_000_000 + offset)
}

private extension Array {
    var single: Element? {
        count == 1 ? self[0] : nil
    }

    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
