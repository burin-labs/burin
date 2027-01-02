import XCTest
@testable import BurinApp
import BurinServices
import CanvasCore
import CollaborationEngine
@testable import BurinCore

@MainActor
final class DashboardViewModelTests: XCTestCase {
    func testConfigureSeedsDefaultDashboardSections() throws {
        let fixture = try makeFixture()
        let viewModel = makeViewModel()

        viewModel.configure(projectRoot: fixture.workspace.path)

        XCTAssertEqual(
            viewModel.document?.sections.map(\.id),
            DashboardHomeDefaults.sections.map(\.id)
        )
        XCTAssertEqual(viewModel.document?.sections.map(\.title), [
            "Start My Day",
            "Tasks",
            "Jobs",
            "Profile Bulletins",
            "Info",
            "Widgets / Pinned Artifacts"
        ])
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: fixture.workspace.appendingPathComponent(".burin/home/dashboard.json").path
        ))
    }

    func testTaskCrudPersistsThroughReload() throws {
        let fixture = try makeFixture()
        let viewModel = makeViewModel(generatedIDs: ["task-card"])
        viewModel.configure(projectRoot: fixture.workspace.path)

        var draft = viewModel.makeCreateDraft(kind: .task)
        draft.title = "Review home dashboard"
        draft.summary = "Check the native surface before opening the PR."
        draft.priority = .high
        XCTAssertTrue(viewModel.save(draft))

        let created = try XCTUnwrap(taskCard(in: viewModel.document))
        XCTAssertEqual(created.id, "task-card")
        XCTAssertEqual(taskDetails(created)?.status, .todo)
        XCTAssertEqual(taskDetails(created)?.priority, .high)

        XCTAssertTrue(viewModel.updateTaskStatus(
            sectionID: DashboardHomeDefaults.tasksSectionID,
            cardID: created.id,
            status: .done
        ))
        XCTAssertEqual(taskDetails(taskCard(in: viewModel.document))?.status, .done)

        let reloaded = makeViewModel()
        reloaded.configure(projectRoot: fixture.workspace.path)
        XCTAssertEqual(taskDetails(taskCard(in: reloaded.document))?.title, "Review home dashboard")
        XCTAssertEqual(taskDetails(taskCard(in: reloaded.document))?.status, .done)

        XCTAssertTrue(reloaded.deleteCard(
            sectionID: DashboardHomeDefaults.tasksSectionID,
            cardID: created.id
        ))
        XCTAssertNil(taskCard(in: reloaded.document))
    }

    func testCreatingTaskCreatesLinkedTemplateCanvasAndReopensSameCanvas() throws {
        let fixture = try makeFixture()
        let viewModel = makeViewModel(generatedIDs: ["task-card"])
        viewModel.configure(projectRoot: fixture.workspace.path)

        var draft = viewModel.makeCreateDraft(kind: .task)
        draft.title = "Build the task canvas"
        draft.summary = "Keep task context and receipts together."
        XCTAssertTrue(viewModel.save(draft))

        let created = try XCTUnwrap(taskCard(in: viewModel.document))
        let canvasID = try XCTUnwrap(taskDetails(created)?.canvasID)
        let canvasStore = makeCanvasStore(projectRoot: fixture.workspace.path)
        let canvas = try XCTUnwrap(canvasStore.load(canvasId: canvasID))

        XCTAssertTrue(canvas.name.contains(draft.title))
        XCTAssertEqual(canvas.associatedPath, ".burin/home/tasks/task-card")
        XCTAssertEqual(canvasStore.listCanvases().map(\.id), [canvasID])
        XCTAssertTrue(canvasLabels(canvas).contains(draft.title))

        let reloaded = makeViewModel()
        reloaded.configure(projectRoot: fixture.workspace.path)
        XCTAssertEqual(taskDetails(taskCard(in: reloaded.document))?.canvasID, canvasID)

        let reopened = try XCTUnwrap(reloaded.ensureTaskCanvas(
            sectionID: DashboardHomeDefaults.tasksSectionID,
            cardID: created.id
        ))
        XCTAssertEqual(reopened.id, canvasID)
        XCTAssertEqual(makeCanvasStore(projectRoot: fixture.workspace.path).listCanvases().count, 1)
    }

    func testCreateTaskFromChatReusesConversationTaskAndCanvas() throws {
        let fixture = try makeFixture()
        let viewModel = makeViewModel(generatedIDs: ["task-card", "unused"])
        viewModel.configure(projectRoot: fixture.workspace.path)

        let request = DashboardChatTaskRequest(
            title: "Investigate flaky eval",
            summary: "Chat identified a failing fixture.",
            conversationID: "conversation-1",
            workflowID: "workflow-1",
            runIDs: ["run-1", "run-1"],
            githubRefs: [
                DashboardExternalRef(
                    id: "issue-644",
                    kind: .github,
                    label: "Issue #644",
                    url: "https://github.com/example-org/example-repo/issues/644"
                )
            ],
            widgetRefs: [
                DashboardWidgetRef(id: "widget-1", kind: .native, title: "Eval Summary")
            ]
        )

        let created = try XCTUnwrap(viewModel.createTaskFromChat(request))
        let task = try XCTUnwrap(taskDetails(created))
        let canvasID = try XCTUnwrap(task.canvasID)

        XCTAssertEqual(task.conversationID, "conversation-1")
        XCTAssertEqual(task.workflowID, "workflow-1")
        XCTAssertEqual(task.runIDs, ["run-1"])
        XCTAssertEqual(task.githubRefs.single?.label, "Issue #644")
        XCTAssertEqual(task.widgetRefs.single?.title, "Eval Summary")
        XCTAssertEqual(makeCanvasStore(projectRoot: fixture.workspace.path).listCanvases().count, 1)

        let reused = try XCTUnwrap(viewModel.createTaskFromChat(DashboardChatTaskRequest(
            title: "Investigate flaky eval again",
            conversationID: "conversation-1",
            runIDs: ["run-2"],
            githubRefs: [
                DashboardExternalRef(
                    id: "pr-700",
                    kind: .github,
                    label: "PR #700",
                    url: "https://github.com/example-org/example-repo/pull/700"
                )
            ]
        )))
        let reusedTask = try XCTUnwrap(taskDetails(reused))
        XCTAssertEqual(reused.id, created.id)
        XCTAssertEqual(reusedTask.canvasID, canvasID)
        XCTAssertEqual(reusedTask.runIDs, ["run-1", "run-2"])
        XCTAssertEqual(reusedTask.githubRefs.map(\.label), ["Issue #644", "PR #700"])
        XCTAssertEqual(taskCards(in: viewModel.document).count, 1)
        XCTAssertEqual(makeCanvasStore(projectRoot: fixture.workspace.path).listCanvases().count, 1)
    }

    func testAssociateTaskConversationByCanvasID() throws {
        let fixture = try makeFixture()
        let viewModel = makeViewModel(generatedIDs: ["task-card"])
        viewModel.configure(projectRoot: fixture.workspace.path)

        var draft = viewModel.makeCreateDraft(kind: .task)
        draft.title = "Review the annotated task"
        XCTAssertTrue(viewModel.save(draft))

        let created = try XCTUnwrap(taskCard(in: viewModel.document))
        let canvasID = try XCTUnwrap(taskDetails(created)?.canvasID)
        let updated = try XCTUnwrap(viewModel.associateTaskConversation(
            canvasID: canvasID,
            conversationID: "conversation-645"
        ))

        XCTAssertEqual(updated.id, created.id)
        XCTAssertEqual(taskDetails(updated)?.conversationID, "conversation-645")
        XCTAssertEqual(viewModel.taskCard(forCanvasID: canvasID)?.card.id, created.id)

        let reloaded = makeViewModel()
        reloaded.configure(projectRoot: fixture.workspace.path)
        XCTAssertEqual(
            taskDetails(taskCard(in: reloaded.document))?.conversationID,
            "conversation-645"
        )
    }

    func testDeletingTaskDoesNotDeleteLinkedCanvas() throws {
        let fixture = try makeFixture()
        let viewModel = makeViewModel(generatedIDs: ["task-card"])
        viewModel.configure(projectRoot: fixture.workspace.path)

        var draft = viewModel.makeCreateDraft(kind: .task)
        draft.title = "Keep receipts"
        XCTAssertTrue(viewModel.save(draft))

        let created = try XCTUnwrap(taskCard(in: viewModel.document))
        let canvasID = try XCTUnwrap(taskDetails(created)?.canvasID)
        XCTAssertTrue(viewModel.deleteCard(
            sectionID: DashboardHomeDefaults.tasksSectionID,
            cardID: created.id
        ))

        XCTAssertNil(taskCard(in: viewModel.document))
        XCTAssertNotNil(makeCanvasStore(projectRoot: fixture.workspace.path).load(canvasId: canvasID))
    }

    func testRejectsInvalidDraftWithoutWriting() throws {
        let fixture = try makeFixture()
        let viewModel = makeViewModel(generatedIDs: ["unused"])
        viewModel.configure(projectRoot: fixture.workspace.path)

        var draft = viewModel.makeCreateDraft(kind: .info)
        draft.title = "Release"

        XCTAssertFalse(viewModel.save(draft))
        XCTAssertFalse(try XCTUnwrap(viewModel.errorMessage).isEmpty)
        XCTAssertNil(infoCard(in: viewModel.document))
    }

    func testInboxJobAndInfoCardsPersistThroughReload() throws {
        let fixture = try makeFixture()
        let viewModel = makeViewModel(generatedIDs: ["inbox-card", "job-card", "info-card"])
        viewModel.configure(projectRoot: fixture.workspace.path)

        var inboxDraft = viewModel.makeCreateDraft(kind: .inbox)
        inboxDraft.summary = "Review overnight failures"
        inboxDraft.inboxSource = .github
        inboxDraft.priority = .urgent
        XCTAssertTrue(viewModel.save(inboxDraft))

        var jobDraft = viewModel.makeCreateDraft(kind: .job)
        jobDraft.title = "Sync scheduled jobs"
        jobDraft.summary = "Refresh latest Harn run state."
        jobDraft.jobStatus = .queued
        XCTAssertTrue(viewModel.save(jobDraft))

        var infoDraft = viewModel.makeCreateDraft(kind: .info)
        infoDraft.title = "Release note"
        infoDraft.body = "Keep Home native until widgets need richer rendering."
        XCTAssertTrue(viewModel.save(infoDraft))

        XCTAssertTrue(viewModel.updateInboxState(
            sectionID: DashboardHomeDefaults.startSectionID,
            cardID: "inbox-card",
            state: .dismissed
        ))
        XCTAssertTrue(viewModel.updateJobStatus(
            sectionID: DashboardHomeDefaults.jobsSectionID,
            cardID: "job-card",
            status: .running
        ))

        let originalInfoCard = try XCTUnwrap(infoCard(in: viewModel.document))
        var editInfoDraft = try XCTUnwrap(viewModel.makeEditDraft(
            sectionID: DashboardHomeDefaults.infoSectionID,
            card: originalInfoCard
        ))
        editInfoDraft.title = "Updated release note"
        editInfoDraft.body = "Native cards remain the primary Home surface."
        editInfoDraft.detailURL = "https://example.com/home"
        XCTAssertTrue(viewModel.save(editInfoDraft))

        let reloaded = makeViewModel()
        reloaded.configure(projectRoot: fixture.workspace.path)

        XCTAssertEqual(inboxDetails(inboxCard(in: reloaded.document))?.state, .dismissed)
        XCTAssertEqual(inboxDetails(inboxCard(in: reloaded.document))?.source, .github)
        XCTAssertEqual(jobDetails(jobCard(in: reloaded.document))?.status, .running)
        XCTAssertEqual(infoDetails(infoCard(in: reloaded.document))?.title, "Updated release note")
        XCTAssertEqual(infoDetails(infoCard(in: reloaded.document))?.detailURL, "https://example.com/home")
    }

    func testStartMyDayFixtureActionsPersistAndConvertToTaskCanvas() throws {
        let fixture = try makeFixture()
        let off = makeViewModel()
        off.configure(projectRoot: fixture.workspace.path)
        XCTAssertFalse(off.importStartMyDayFixtures())
        XCTAssertTrue(inboxCards(in: off.document).isEmpty)
        let flagsRoot = fixture.workspace.appendingPathComponent("dogfood-flags")
        try FileManager.default.createDirectory(at: flagsRoot, withIntermediateDirectories: true)
        try Data("{\"launch.dashboardFixtureImporter\":true}".utf8).write(to: flagsRoot.appendingPathComponent("flags.local.json"))
        let viewModel = makeViewModel(generatedIDs: ["converted-task"], flags: FeatureFlags(basePath: { flagsRoot }))
        viewModel.configure(projectRoot: fixture.workspace.path)

        XCTAssertTrue(viewModel.importStartMyDayFixtures())
        let imported = inboxCards(in: viewModel.document)
        XCTAssertEqual(imported.map(\.id), [
            "fixture-start-my-day-slack-release",
            "fixture-start-my-day-local-harn-eval",
            "fixture-start-my-day-github-triage"
        ])
        XCTAssertEqual(imported.compactMap { inboxDetails($0)?.feedOrigin }, [
            .localFixture,
            .localHarn,
            .localHarn
        ])

        XCTAssertTrue(viewModel.dismissInboxCard(
            sectionID: DashboardHomeDefaults.startSectionID,
            cardID: "fixture-start-my-day-slack-release"
        ))
        XCTAssertTrue(viewModel.snoozeInboxCard(
            sectionID: DashboardHomeDefaults.startSectionID,
            cardID: "fixture-start-my-day-local-harn-eval"
        ))
        let task = try XCTUnwrap(viewModel.convertInboxToTask(
            sectionID: DashboardHomeDefaults.startSectionID,
            cardID: "fixture-start-my-day-github-triage"
        ))
        let taskDetails = try XCTUnwrap(taskDetails(task))
        let canvasID = try XCTUnwrap(taskDetails.canvasID)

        XCTAssertEqual(task.id, "converted-task")
        XCTAssertEqual(taskDetails.title, "Convert this card to a task and open the task canvas.")
        XCTAssertEqual(taskDetails.githubRefs.single?.externalID, "example-repo#650")
        XCTAssertEqual(task.sourceLinks.single?.externalID, "example-repo#650")
        XCTAssertEqual(makeCanvasStore(projectRoot: fixture.workspace.path).listCanvases().count, 1)
        let canvas = try XCTUnwrap(makeCanvasStore(projectRoot: fixture.workspace.path).load(canvasId: canvasID))
        XCTAssertTrue(canvasLabels(canvas).contains { $0.contains("Issue #650") })
        XCTAssertTrue(canvasLabels(canvas).contains { $0.contains("GitHub triage") })

        let reloaded = makeViewModel()
        reloaded.configure(projectRoot: fixture.workspace.path)
        let reloadedInbox = inboxCards(in: reloaded.document)
        XCTAssertEqual(inboxDetails(reloadedInbox[safe: 0])?.state, .dismissed)
        XCTAssertEqual(inboxDetails(reloadedInbox[safe: 0])?.dismissedAt, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(inboxDetails(reloadedInbox[safe: 1])?.state, .snoozed)
        XCTAssertEqual(inboxDetails(reloadedInbox[safe: 1])?.snoozedUntil, Date(timeIntervalSince1970: 1_800_086_400))
        XCTAssertEqual(inboxDetails(reloadedInbox[safe: 2])?.state, .convertedToTask)
        XCTAssertEqual(inboxDetails(reloadedInbox[safe: 2])?.convertedTaskCardID, "converted-task")
        XCTAssertEqual(taskCards(in: reloaded.document).single?.id, "converted-task")

        let events = try dashboardEvents(in: fixture.workspace)
        XCTAssertTrue(eventLogContainsInboxState(events, cardID: "fixture-start-my-day-slack-release", state: .dismissed))
        XCTAssertTrue(eventLogContainsInboxState(events, cardID: "fixture-start-my-day-local-harn-eval", state: .snoozed))
        XCTAssertTrue(eventLogContainsInboxState(events, cardID: "fixture-start-my-day-github-triage", state: .convertedToTask))
        XCTAssertTrue(eventLogContainsTask(events, cardID: "converted-task"))
    }

    func testReviewingDashboardBulletinWritesAndForgetsTheMemory() async throws {
        let fixture = try makeFixture()
        let service = DashboardHostService(
            projectRoot: fixture.workspace.path,
            clock: { Date(timeIntervalSince1970: 1_800_000_000) },
            idGenerator: { "bulletin-card" }
        )
        let response = service.invoke(
            operation: "write_bulletin",
            params: .object([
                "bullet": .string("Prefer local models for evaluation passes."),
                "confidence": .string(AgentMemoryConfidence.high.rawValue)
            ])
        )
        XCTAssertEqual(response.objectValue?["ok"]?.boolValue, true)

        let memories = FakeProjectMemoryStore()
        let viewModel = makeViewModel(memories: memories)
        viewModel.configure(projectRoot: fixture.workspace.path)
        let pending = try XCTUnwrap(bulletinCard(in: viewModel.document))
        guard case .bulletin(let pendingBulletin) = pending.content else {
            return XCTFail("expected bulletin")
        }
        XCTAssertEqual(pendingBulletin.state, .pendingReview)

        let proposed = await memories.added
        XCTAssertTrue(proposed.isEmpty, "a proposal writes no memory before review")

        let accepted = await viewModel.reviewBulletin(
            sectionID: DashboardHomeDefaults.bulletinsSectionID,
            cardID: pending.id,
            state: .accepted
        )
        XCTAssertTrue(accepted)

        guard case .bulletin(let acceptedBulletin) = bulletinCard(in: viewModel.document)?.content else {
            return XCTFail("expected accepted bulletin")
        }
        XCTAssertEqual(acceptedBulletin.state, .accepted)
        let added = await memories.added
        XCTAssertEqual(added.map(\.text), ["Prefer local models for evaluation passes."])
        XCTAssertEqual(added.first?.status, .accepted)
        XCTAssertEqual(added.first?.source, "agent_proposed")
        XCTAssertEqual(added.first?.confidence, .high)
        let memoryID = try XCTUnwrap(acceptedBulletin.memoryRecordID)

        let deleted = await viewModel.deleteBulletin(
            sectionID: DashboardHomeDefaults.bulletinsSectionID,
            cardID: pending.id
        )
        XCTAssertTrue(deleted)
        let forgotten = await memories.forgotten
        XCTAssertEqual(forgotten, [memoryID])
    }

    /// The memory screen can forget a bulletin's rule behind the card's back,
    /// and a memory write can fail after the old memory was forgotten. Neither
    /// may leave the card stuck pointing at a memory that is gone.
    func testBulletinRecoversWhenItsMemoryIsGoneOrAWriteFailsHalfway() async throws {
        let fixture = try makeFixture()
        _ = DashboardHostService(
            projectRoot: fixture.workspace.path,
            clock: { Date(timeIntervalSince1970: 1_800_000_000) },
            idGenerator: { "bulletin-card" }
        ).invoke(operation: "write_bulletin", params: .object(["bullet": .string("Run make check first.")]))
        let memories = FakeProjectMemoryStore()
        let viewModel = makeViewModel(memories: memories)
        viewModel.configure(projectRoot: fixture.workspace.path)
        let section = DashboardHomeDefaults.bulletinsSectionID
        let cardID = try XCTUnwrap(bulletinCard(in: viewModel.document)).id
        struct NotABulletin: Error {}
        func current() throws -> BulletinCard {
            guard case .bulletin(let bulletin) = bulletinCard(in: viewModel.document)?.content else {
                throw NotABulletin()
            }
            return bulletin
        }

        let accepted = await viewModel.reviewBulletin(sectionID: section, cardID: cardID, state: .accepted)
        XCTAssertTrue(accepted)
        let firstID = try XCTUnwrap(current().memoryRecordID)
        // Forgotten on the memory screen; the card still holds the id.
        try await memories.forget(id: firstID, scope: .project)
        let rejected = await viewModel.reviewBulletin(sectionID: section, cardID: cardID, state: .rejected)
        XCTAssertTrue(rejected, "rejecting a bulletin whose memory is already gone must not get stuck")
        XCTAssertEqual(try current().state, .rejected)
        XCTAssertNil(try current().memoryRecordID)

        let reaccepted = await viewModel.reviewBulletin(sectionID: section, cardID: cardID, state: .accepted)
        XCTAssertTrue(reaccepted)
        let secondID = try XCTUnwrap(current().memoryRecordID)
        await memories.failNextAdd(with: .storeUnavailable("injected"))
        let failed = await viewModel.reviewBulletin(sectionID: section, cardID: cardID, state: .accepted)
        XCTAssertFalse(failed)
        let forgottenAfterFailure = await memories.forgotten
        XCTAssertEqual(forgottenAfterFailure, [firstID, secondID], "the old memory was forgotten before the add failed")
        XCTAssertNil(try current().memoryRecordID, "the card must not point at the memory it just forgot")
        XCTAssertEqual(try current().state, .pendingReview, "and must not claim to be accepted")

        let retried = await viewModel.reviewBulletin(sectionID: section, cardID: cardID, state: .accepted)
        XCTAssertTrue(retried, "the next review proceeds instead of repeating a refusal")
        XCTAssertEqual(try current().state, .accepted)
        let deleted = await viewModel.deleteBulletin(sectionID: section, cardID: cardID)
        XCTAssertTrue(deleted)
    }

    func testHomeSteelThreadFixtureCoversDashboardCanvasWidgetBulletinInboxAndRestart() async throws {
        let steelThread = try loadHomeSteelThreadFixture()
        let fixture = try makeFixture()
        let memories = FakeProjectMemoryStore()
        let viewModel = makeViewModel(
            generatedIDs: ["agent-task-card", "converted-github-task"],
            memories: memories
        )
        viewModel.configure(projectRoot: fixture.workspace.path)

        let createdTask = try XCTUnwrap(viewModel.createTaskFromChat(steelThread.chatTask.request))
        let task = try XCTUnwrap(taskDetails(createdTask))
        let taskCanvasID = try XCTUnwrap(task.canvasID)
        let canvasStore = makeCanvasStore(projectRoot: fixture.workspace.path)
        XCTAssertNotNil(canvasStore.load(canvasId: taskCanvasID))
        XCTAssertEqual(task.conversationID, steelThread.chatTask.conversationID)
        XCTAssertEqual(task.workflowID, steelThread.chatTask.workflowID)
        XCTAssertEqual(task.runIDs, ["run-home-001"])
        XCTAssertEqual(task.githubRefs.single?.externalID, "example-repo#651")
        XCTAssertEqual(task.slackRefs.single?.externalID, "C0123:1800000651")

        let host = DashboardHostService(
            projectRoot: fixture.workspace.path,
            clock: { Date(timeIntervalSince1970: 1_800_000_000) },
            idGenerator: { UUID().uuidString }
        )
        try attachWidget(steelThread.widget, to: createdTask.id, host: host)
        viewModel.reload()
        try verifyWidgetAttached(steelThread.widget, taskID: createdTask.id, viewModel: viewModel)

        try await writeAndReviewBulletins(steelThread.bulletins, viewModel: viewModel, host: host)
        // Only accepted bulletins become memories; a rejected one writes none.
        let added = await memories.added
        XCTAssertEqual(
            Set(added.map { "\($0.text)|\($0.status.rawValue)" }),
            [
                "Prefer one Home task per launch review thread.|accepted",
                "Use Home widgets only for high-signal release status.|accepted"
            ]
        )

        try scheduleHarnJob(steelThread.harnJob, status: .running, host: host)
        try scheduleHarnJob(steelThread.harnJob, status: .succeeded, host: host)
        viewModel.reload()
        XCTAssertEqual(jobDetails(jobCard(in: viewModel.document))?.status, .succeeded)
        XCTAssertEqual(jobDetails(jobCard(in: viewModel.document))?.harnRunID, steelThread.harnJob.harnRunID)

        try importInboxEvents(steelThread.inboxEvents, into: viewModel)
        XCTAssertEqual(Set(inboxCards(in: viewModel.document).map(\.id)), ["mock-slack-triage", "mock-github-triage"])
        let converted = try XCTUnwrap(viewModel.convertInboxToTask(
            sectionID: DashboardHomeDefaults.startSectionID,
            cardID: steelThread.convertInboxID
        ))
        let convertedTask = try XCTUnwrap(taskDetails(converted))
        let convertedCanvasID = try XCTUnwrap(convertedTask.canvasID)
        XCTAssertEqual(converted.id, "converted-github-task")
        XCTAssertEqual(convertedTask.githubRefs.single?.externalID, "example-repo#652")
        XCTAssertNotNil(canvasStore.load(canvasId: convertedCanvasID))

        try verifySteelThreadPersistence(
            fixture: fixture,
            steelThread: steelThread,
            taskCanvasID: taskCanvasID,
            convertedCanvasID: convertedCanvasID,
            canvasStore: canvasStore
        )
    }
}

// MARK: - Private helpers

private extension DashboardViewModelTests {

    func verifyWidgetAttached(
        _ widget: HomeSteelThreadWidgetFixture,
        taskID: String,
        viewModel: DashboardViewModel
    ) throws {
        let taskWithWidget = try XCTUnwrap(taskCard(in: viewModel.document))
        XCTAssertEqual(taskWithWidget.widgetRefs.single?.id, widget.id)
        XCTAssertEqual(taskWithWidget.widgetRefs.single?.kind, .web)
        XCTAssertEqual(taskWithWidget.widgetRefs.single?.manifestPath, "widgets/home_launch_widget/manifest.json")
        let widgetManifest = try DashboardViewModel.loadWidgetManifest(
            store: try XCTUnwrap(viewModel.store),
            widgetID: widget.id
        )
        XCTAssertEqual(widgetManifest.title, widget.title)
        XCTAssertEqual(widgetManifest.fallback.plainText, widget.fallback)
    }

    func verifySteelThreadPersistence(
        fixture: (root: URL, workspace: URL),
        steelThread: HomeSteelThreadFixture,
        taskCanvasID: String,
        convertedCanvasID: String,
        canvasStore: CanvasStore
    ) throws {
        let restarted = makeViewModel()
        restarted.configure(projectRoot: fixture.workspace.path)
        let restartedTasks = taskCards(in: restarted.document)
        XCTAssertEqual(Set(restartedTasks.map(\.id)), ["agent-task-card", "converted-github-task"])
        XCTAssertEqual(
            restarted.taskCard(forCanvasID: taskCanvasID)?.task.widgetRefs.count,
            0,
            "Host-attached widgets live on the dashboard card, not inside the task payload."
        )
        XCTAssertEqual(taskCard(in: restarted.document)?.widgetRefs.single?.id, steelThread.widget.id)
        XCTAssertNotNil(canvasStore.load(canvasId: taskCanvasID))
        XCTAssertNotNil(canvasStore.load(canvasId: convertedCanvasID))
        XCTAssertEqual(jobDetails(jobCard(in: restarted.document))?.status, .succeeded)
        XCTAssertEqual(
            inboxDetails(inboxCards(in: restarted.document).first { $0.id == steelThread.convertInboxID })?.state,
            .convertedToTask
        )
        XCTAssertEqual(
            bulletinCards(in: restarted.document).compactMap { card -> DashboardBulletinState? in
                guard case .bulletin(let bulletin) = card.content else { return nil }
                return bulletin.state
            }.sorted(by: { $0.rawValue < $1.rawValue }),
            [.accepted, .accepted, .rejected]
        )
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: fixture.workspace.appendingPathComponent(".burin/home/dashboard.json").path
        ))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: fixture.workspace.appendingPathComponent(".burin/home/events.jsonl").path
        ))
    }

    func makeViewModel(
        generatedIDs: [String] = [],
        flags: FeatureFlags = .shared,
        memories: FakeProjectMemoryStore = FakeProjectMemoryStore()
    ) -> DashboardViewModel {
        var ids = generatedIDs
        return DashboardViewModel(
            featureFlags: flags,
            clock: { Date(timeIntervalSince1970: 1_800_000_000) },
            idGenerator: {
                if ids.isEmpty { return UUID().uuidString }
                return ids.removeFirst()
            },
            memoryStoreFactory: { _ in memories }
        )
    }

    func taskCard(in document: DashboardDocument?) -> DashboardCard? {
        document?
            .sections
            .first { $0.id == DashboardHomeDefaults.tasksSectionID }?
            .cards
            .first
    }

    func infoCard(in document: DashboardDocument?) -> DashboardCard? {
        document?
            .sections
            .first { $0.id == DashboardHomeDefaults.infoSectionID }?
            .cards
            .first
    }

    func inboxCard(in document: DashboardDocument?) -> DashboardCard? {
        document?
            .sections
            .first { $0.id == DashboardHomeDefaults.startSectionID }?
            .cards
            .first
    }

    func inboxCards(in document: DashboardDocument?) -> [DashboardCard] {
        document?
            .sections
            .first { $0.id == DashboardHomeDefaults.startSectionID }?
            .cards ?? []
    }

    func jobCard(in document: DashboardDocument?) -> DashboardCard? {
        document?
            .sections
            .first { $0.id == DashboardHomeDefaults.jobsSectionID }?
            .cards
            .first
    }

    func bulletinCard(in document: DashboardDocument?) -> DashboardCard? {
        document?
            .sections
            .first { $0.id == DashboardHomeDefaults.bulletinsSectionID }?
            .cards
            .first
    }

    func bulletinCards(in document: DashboardDocument?) -> [DashboardCard] {
        document?
            .sections
            .first { $0.id == DashboardHomeDefaults.bulletinsSectionID }?
            .cards ?? []
    }

    func taskCards(in document: DashboardDocument?) -> [DashboardCard] {
        document?
            .sections
            .first { $0.id == DashboardHomeDefaults.tasksSectionID }?
            .cards ?? []
    }

    func taskDetails(_ card: DashboardCard?) -> TaskCard? {
        guard case .task(let task) = card?.content else { return nil }
        return task
    }

    func inboxDetails(_ card: DashboardCard?) -> InboxCard? {
        guard case .inbox(let inbox) = card?.content else { return nil }
        return inbox
    }

    func jobDetails(_ card: DashboardCard?) -> JobCard? {
        guard case .job(let job) = card?.content else { return nil }
        return job
    }

    func infoDetails(_ card: DashboardCard?) -> InfoCard? {
        guard case .info(let info) = card?.content else { return nil }
        return info
    }

    func makeCanvasStore(projectRoot: String) -> CanvasStore {
        CanvasStore(projectRoot: projectRoot, siteId: SiteID("test-site"))
    }

    func canvasLabels(_ canvas: CanvasDocumentData) -> [String] {
        canvas.visibleElements.map(\.label.value)
    }

    func dashboardEvents(in workspace: URL) throws -> [DashboardEvent] {
        let eventLog = try String(
            contentsOf: workspace.appendingPathComponent(".burin/home/events.jsonl"),
            encoding: .utf8
        )
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try eventLog.split(separator: "\n").map { line in
            try decoder.decode(DashboardEvent.self, from: Data(line.utf8))
        }
    }

    func eventLogContainsInboxState(
        _ events: [DashboardEvent],
        cardID: String,
        state: DashboardInboxState
    ) -> Bool {
        events.contains { event in
            guard case .upsertCard(let sectionID, let card) = event.payload,
                  sectionID == DashboardHomeDefaults.startSectionID,
                  card.id == cardID,
                  case .inbox(let inbox) = card.content else {
                return false
            }
            return inbox.state == state
        }
    }

    func eventLogContainsTask(_ events: [DashboardEvent], cardID: String) -> Bool {
        events.contains { event in
            guard case .upsertCard(let sectionID, let card) = event.payload,
                  sectionID == DashboardHomeDefaults.tasksSectionID,
                  card.id == cardID,
                  case .task = card.content else {
                return false
            }
            return true
        }
    }

    func makeFixture() throws -> (root: URL, workspace: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-dashboard-view-model-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (root, workspace)
    }

    func loadHomeSteelThreadFixture() throws -> HomeSteelThreadFixture {
        let file = URL(fileURLWithPath: #filePath)
        let testsRoot = file
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixtureURL = testsRoot
            .appendingPathComponent("BurinCoreTests/Fixtures/Dashboard/home-steel-thread.json")
        let data = try Data(contentsOf: fixtureURL)
        let decoder = JSONDecoder()
        return try decoder.decode(HomeSteelThreadFixture.self, from: data)
    }

    func attachWidget(
        _ widget: HomeSteelThreadWidgetFixture,
        to cardID: String,
        host: DashboardHostService
    ) throws {
        let source = DashboardWidgetSource.inlineHTML(widget.html)
        let manifest = DashboardWidgetManifest(
            widgetID: widget.id,
            version: "1.0.0",
            title: widget.title,
            summary: widget.summary,
            fallback: DashboardWidgetFallback(plainText: widget.fallback),
            provenance: DashboardProvenance(source: .agent, actorID: "home-steel-thread"),
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            source: source,
            capabilities: [.hostBridge],
            networkPolicy: .denyAll,
            hostActions: widget.hostActions.map {
                DashboardWidgetHostAction(name: $0.name, summary: $0.summary)
            },
            contentHash: try DashboardWidgetManifestLoader.computeContentDigest(
                source: source,
                bundleRoot: nil
            )
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let manifestValue = try JSONDecoder().decode(ACPValue.self, from: encoder.encode(manifest))
        let response = host.invoke(
            operation: "attach_widget",
            params: .object([
                "card_id": .string(cardID),
                "widget_id": .string(widget.id),
                "kind": .string(DashboardWidgetKind.web.rawValue),
                "title": .string(widget.title),
                "manifest": manifestValue
            ])
        )
        XCTAssertEqual(response.objectValue?["ok"]?.boolValue, true)
    }

    func writeAndReviewBulletins(
        _ bulletins: [HomeSteelThreadBulletinFixture],
        viewModel: DashboardViewModel,
        host: DashboardHostService
    ) async throws {
        for bulletin in bulletins {
            let response = host.invoke(
                operation: "write_bulletin",
                params: .object([
                    "card_id": .string(bulletin.id),
                    "bullet": .string(bulletin.bullet),
                    "confidence": .string(AgentMemoryConfidence.high.rawValue)
                ])
            )
            XCTAssertEqual(response.objectValue?["ok"]?.boolValue, true)
        }
        viewModel.reload()

        for bulletin in bulletins {
            if bulletin.finalBullet != bulletin.bullet {
                try editBulletin(
                    cardID: bulletin.id,
                    text: bulletin.finalBullet,
                    viewModel: viewModel
                )
            }
            let reviewed = await viewModel.reviewBulletin(
                sectionID: DashboardHomeDefaults.bulletinsSectionID,
                cardID: bulletin.id,
                state: bulletin.reviewState
            )
            XCTAssertTrue(reviewed)
        }
    }

    func editBulletin(
        cardID: String,
        text: String,
        viewModel: DashboardViewModel
    ) throws {
        guard let store = viewModel.store,
              var card = viewModel.cardMatching(
                sectionID: DashboardHomeDefaults.bulletinsSectionID,
                cardID: cardID
              ),
              case .bulletin(var bulletin) = card.content else {
            return XCTFail("expected bulletin card \(cardID)")
        }
        bulletin.bullet = text
        bulletin.summary = text
        card.content = .bulletin(bulletin)
        card.updatedAt = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(viewModel.record(
            store: store,
            payload: .upsertCard(sectionID: DashboardHomeDefaults.bulletinsSectionID, card: card)
        ))
    }

    func scheduleHarnJob(
        _ job: HomeSteelThreadJobFixture,
        status: DashboardJobStatus,
        host: DashboardHostService
    ) throws {
        let response = host.invoke(
            operation: "schedule_job",
            params: .object([
                "card_id": .string(job.id),
                "title": .string(job.title),
                "summary": .string(job.summary),
                "status": .string(status.rawValue),
                "job_id": .string(job.jobID),
                "harn_run_id": .string(job.harnRunID),
                "harn_workflow_id": .string(job.harnWorkflowID)
            ])
        )
        XCTAssertEqual(response.objectValue?["ok"]?.boolValue, true)
    }

    func importInboxEvents(
        _ events: [HomeSteelThreadInboxFixture],
        into viewModel: DashboardViewModel
    ) throws {
        guard let store = viewModel.store else {
            return XCTFail("expected configured dashboard store")
        }
        for event in events {
            let card = event.card(now: Date(timeIntervalSince1970: 1_800_000_000))
            XCTAssertTrue(viewModel.record(
                store: store,
                payload: .upsertCard(sectionID: DashboardHomeDefaults.startSectionID, card: card)
            ))
        }
    }
}

private extension Array {
    var single: Element? {
        count == 1 ? self[0] : nil
    }

    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

private struct HomeSteelThreadFixture: Decodable {
    var chatTask: HomeSteelThreadTaskFixture
    var widget: HomeSteelThreadWidgetFixture
    var bulletins: [HomeSteelThreadBulletinFixture]
    var harnJob: HomeSteelThreadJobFixture
    var inboxEvents: [HomeSteelThreadInboxFixture]
    var convertInboxID: String

    private enum CodingKeys: String, CodingKey {
        case chatTask = "chat_task"
        case widget
        case bulletins
        case harnJob = "harn_job"
        case inboxEvents = "inbox_events"
        case convertInboxID = "convert_inbox_id"
    }
}

private struct HomeSteelThreadTaskFixture: Decodable {
    var title: String
    var summary: String
    var conversationID: String
    var workflowID: String
    var runIDs: [String]
    var githubRefs: [HomeSteelThreadExternalRefFixture]
    var slackRefs: [HomeSteelThreadExternalRefFixture]

    var request: DashboardChatTaskRequest {
        DashboardChatTaskRequest(
            title: title,
            summary: summary,
            conversationID: conversationID,
            workflowID: workflowID,
            runIDs: runIDs,
            githubRefs: githubRefs.map(\.dashboardRef),
            slackRefs: slackRefs.map(\.dashboardRef)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case title
        case summary
        case conversationID = "conversation_id"
        case workflowID = "workflow_id"
        case runIDs = "run_ids"
        case githubRefs = "github_refs"
        case slackRefs = "slack_refs"
    }
}

private struct HomeSteelThreadWidgetFixture: Decodable {
    var id: String
    var title: String
    var summary: String
    var html: String
    var fallback: String
    var hostActions: [HomeSteelThreadHostActionFixture]

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case summary
        case html
        case fallback
        case hostActions = "host_actions"
    }
}

private struct HomeSteelThreadHostActionFixture: Decodable {
    var name: String
    var summary: String
}

private struct HomeSteelThreadBulletinFixture: Decodable {
    var id: String
    var bullet: String
    var finalBullet: String
    var reviewState: DashboardBulletinState

    private enum CodingKeys: String, CodingKey {
        case id
        case bullet
        case finalBullet = "final_bullet"
        case reviewState = "review_state"
    }
}

private struct HomeSteelThreadJobFixture: Decodable {
    var id: String
    var title: String
    var summary: String
    var jobID: String
    var harnRunID: String
    var harnWorkflowID: String

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case summary
        case jobID = "job_id"
        case harnRunID = "harn_run_id"
        case harnWorkflowID = "harn_workflow_id"
    }
}
