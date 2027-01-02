import Foundation
import AcceptanceSupport
import XCTest
import BurinCore
@testable import BurinApp

@MainActor
final class ProjectBindingSubmissionTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        SystemIntegrationActionHandler.shared.unregister()
        _ = SystemIntegrationActionQueue.shared.drain()
    }

    override func tearDown() async throws {
        SystemIntegrationActionHandler.shared.unregister()
        _ = SystemIntegrationActionQueue.shared.drain()
        try await super.tearDown()
    }

    func testPromptUsesSelectedFolderBeforeTheConversationIsConfigured() {
        let manager = ConversationManager()
        let workspace = Workspace(primaryPath: "/tmp/finder-selected-project")
        manager.openingWorkspace = workspace
        XCTAssertFalse(manager.hasProjectOpen)
        XCTAssertTrue(manager.deferPromptForOpeningWorkspace("  Explain this folder  "))
        XCTAssertFalse(manager.deferPromptForOpeningWorkspace("A second draft stays in its composer"))
        XCTAssertEqual(manager.pendingSystemIntegrationAction?.action,
            .runAgentTask(prompt: "Explain this folder", projectPath: workspace.primary.path,
                          access: manager.assistantAccess)
        )
        XCTAssertFalse(manager.hasProjectOpen)
    }

    func testNoSelectedFolderKeepsTheNewProjectRouteAvailable() {
        let manager = ConversationManager()
        var received: [SystemIntegrationAction] = []
        SystemIntegrationActionHandler.shared.register { received.append($0) }

        XCTAssertFalse(manager.deferPromptForOpeningWorkspace("Create a project"))
        XCTAssertFalse(manager.hasProjectOpen)
        XCTAssertTrue(received.isEmpty)
    }

    func testOpeningProjectPromptCannotBeReassignedToTheLastRegisteredEditor() {
        let opening = ConversationManager()
        opening.openingWorkspace = Workspace(primaryPath: "/tmp/opening-project")
        let otherWindow = ConversationManager()
        var receivedByOtherWindow: [SystemIntegrationAction] = []
        SystemIntegrationActionHandler.shared.register { action in
            receivedByOtherWindow.append(action)
            otherWindow.reserveProjectPrompt()
        }

        XCTAssertTrue(opening.deferPromptForOpeningWorkspace("Keep this task in its selected folder"))

        XCTAssertTrue(opening.hasDeferredProjectPrompt)
        XCTAssertEqual(opening.pendingSystemIntegrationAction?.action,
                       .runAgentTask(prompt: "Keep this task in its selected folder", projectPath: "/tmp/opening-project",
                                     access: opening.assistantAccess))
        XCTAssertTrue(receivedByOtherWindow.isEmpty)
        XCTAssertFalse(otherWindow.hasDeferredProjectPrompt)
    }

    func testDelayedHistoryProjectionCannotReplaceAnAdmittingFirstPrompt() {
        let manager = ConversationManager()
        XCTAssertNil(manager.chatHistory.activeConversationId)
        let prompt = ChatEntry(kind: .userMessage, text: "The first prompt is already admitted")
        manager.entries = [prompt]
        manager.admittingTurn = true
        let panel = LLMPanelView(conversation: manager, harnSidebarStore: HarnOrchestratorSidebarStore())

        panel.restoreActiveConversationIfNeeded(force: true)

        XCTAssertTrue(manager.admittingTurn)
        XCTAssertEqual(manager.entries.map(\.id), [prompt.id])
    }

    func testEmptyOrRunningSubmissionDoesNotQueueAnotherTurn() {
        let manager = ConversationManager()
        manager.openingWorkspace = Workspace(primaryPath: "/tmp/finder-selected-project")
        var received: [SystemIntegrationAction] = []
        SystemIntegrationActionHandler.shared.register { received.append($0) }

        XCTAssertFalse(manager.deferPromptForOpeningWorkspace(" \n "))
        manager.isProcessing = true
        XCTAssertFalse(manager.deferPromptForOpeningWorkspace("Do something else"))
        XCTAssertTrue(received.isEmpty)
    }

    func testReservationSurvivesBindingAndOnlyItsFirstConsumerCanClaimIt() {
        let manager = ConversationManager()
        manager.openingWorkspace = Workspace(primaryPath: "/tmp/first")
        let reservation = manager.reserveProjectPrompt()
        manager.openingWorkspace = nil

        XCTAssertTrue(manager.hasDeferredProjectPrompt)
        XCTAssertFalse(manager.deferPromptForOpeningWorkspace("A newer draft"))
        XCTAssertTrue(manager.claimProjectPrompt(reservation))
        XCTAssertFalse(manager.claimProjectPrompt(reservation))
        let next = manager.reserveProjectPrompt()
        XCTAssertNotEqual(next, reservation)
        XCTAssertFalse(manager.claimProjectPrompt(reservation))
        XCTAssertTrue(manager.hasDeferredProjectPrompt)
        manager.cancelCurrentOperation()
        XCTAssertFalse(manager.claimProjectPrompt(next))
    }

    func testStopInvalidatesTheQueuedActionBeforeBindingFinishes() {
        let manager = ConversationManager()
        let queued = PendingSystemIntegrationAction(
            action: .runAgentTask(prompt: "Explain this folder", projectPath: "/tmp/first"),
            generation: manager.executionGeneration
        )
        XCTAssertTrue(queued.isCurrent(generation: manager.executionGeneration))
        manager.cancelCurrentOperation()
        XCTAssertFalse(queued.isCurrent(generation: manager.executionGeneration))
    }

    func testWorkspaceSwitchRejectsTheOldActionEvenIfTheOldHistoryFinishes() {
        let manager = ConversationManager()
        let queued = PendingSystemIntegrationAction(
            action: .runAgentTask(prompt: "Explain the first folder", projectPath: "/tmp/first"),
            generation: manager.executionGeneration
        )
        XCTAssertTrue(queued.belongs(to: "/tmp/first"))
        XCTAssertFalse(queued.belongs(to: "/tmp/second"))
        XCTAssertFalse(queued.belongs(to: nil))
    }

    func testEquivalentProjectPathsRetainThePendingAction() {
        let queued = PendingSystemIntegrationAction(
            action: .runAgentTask(prompt: "Explain this folder", projectPath: "/tmp/project/../project/"),
            generation: UUID()
        )
        XCTAssertEqual(queued.action.requestedProjectPath, "/tmp/project")
        XCTAssertTrue(queued.belongs(to: "/tmp/project"))
        XCTAssertFalse(queued.belongs(to: "/tmp/another-project"))
    }

    func testFirstPendingPromptRefusesReplacementUntilItIsStoppedOrTheWorkspaceChanges() {
        let manager = ConversationManager()
        let first = PendingSystemIntegrationAction(
            action: .runAgentTask(prompt: "First task", projectPath: "/tmp/project"),
            generation: manager.executionGeneration
        )
        XCTAssertTrue(first.preservesFirstPrompt(
            against: .openFile(path: "/tmp/project/file.swift", projectPath: "/tmp/project/"),
            generation: manager.executionGeneration
        ))
        XCTAssertTrue(first.preservesFirstPrompt(
            against: .runAgentTask(prompt: "Second task", projectPath: "/tmp/project"),
            generation: manager.executionGeneration
        ))
        XCTAssertFalse(first.preservesFirstPrompt(
            against: .runAgentTask(prompt: "New workspace", projectPath: "/tmp/another"),
            generation: manager.executionGeneration
        ))
        manager.cancelCurrentOperation()
        XCTAssertFalse(first.preservesFirstPrompt(
            against: .runAgentTask(prompt: "After stop", projectPath: "/tmp/project"),
            generation: manager.executionGeneration
        ))
    }

    func testReadyPromptSurvivesAnAbsentComposerAndCanOnlyBeTakenOnce() {
        let manager = ConversationManager()
        manager.configure(apiKey: "", workspace: Workspace(primaryPath: "/tmp/project"))
        let reservation = manager.reserveProjectPrompt()
        XCTAssertTrue(manager.prepareProjectPromptDelivery("First task", reservation: reservation))

        XCTAssertEqual(manager.readyProjectPrompt?.text, "First task")
        XCTAssertNil(manager.takeReadyProjectPrompt(expectedID: UUID()))
        XCTAssertTrue(manager.hasDeferredProjectPrompt)
        XCTAssertEqual(manager.takeReadyProjectPrompt(expectedID: reservation), "First task")
        XCTAssertFalse(manager.hasDeferredProjectPrompt)
        XCTAssertNil(manager.takeReadyProjectPrompt(expectedID: reservation))
    }

    func testReadyPromptCannotBeOverwrittenBeforeItsComposerMounts() {
        let manager = ConversationManager()
        manager.configure(apiKey: "", workspace: Workspace(primaryPath: "/tmp/project"))
        let reservation = manager.reserveProjectPrompt()
        XCTAssertTrue(manager.prepareProjectPromptDelivery("First task", reservation: reservation))

        let secondReservation = manager.reserveProjectPrompt()
        XCTAssertEqual(secondReservation, reservation)
        XCTAssertFalse(manager.prepareProjectPromptDelivery("Second task", reservation: secondReservation))
        XCTAssertTrue(manager.preservesReadyProjectPrompt(
            against: .runAgentTask(prompt: "Second task", projectPath: "/tmp/project/")
        ))
        XCTAssertTrue(manager.preservesReadyProjectPrompt(
            against: .openFile(path: "/tmp/project/file.swift", projectPath: "/tmp/project")
        ))
        XCTAssertFalse(manager.preservesReadyProjectPrompt(
            against: .runAgentTask(prompt: "Other workspace", projectPath: "/tmp/another")
        ))

        XCTAssertEqual(manager.readyProjectPrompt?.text, "First task")
        XCTAssertEqual(manager.takeReadyProjectPrompt(expectedID: reservation), "First task")
    }

    func testReadyPromptCannotCrossStopOrWorkspaceChange() {
        let manager = ConversationManager()
        manager.configure(apiKey: "", workspace: Workspace(primaryPath: "/tmp/project"))
        var reservation = manager.reserveProjectPrompt()
        manager.prepareProjectPromptDelivery("Before stop", reservation: reservation)
        manager.cancelCurrentOperation()
        XCTAssertNil(manager.takeReadyProjectPrompt(expectedID: reservation))

        reservation = manager.reserveProjectPrompt()
        manager.prepareProjectPromptDelivery("Before workspace change", reservation: reservation)
        manager.configure(apiKey: "", workspace: Workspace(primaryPath: "/tmp/another"))
        XCTAssertNil(manager.takeReadyProjectPrompt(expectedID: reservation))
        XCTAssertFalse(manager.hasDeferredProjectPrompt)
    }

    func testReadyPromptWithoutASelectedFolderStillReachesTheComposerRoute() {
        let manager = ConversationManager()
        let reservation = manager.reserveProjectPrompt()
        XCTAssertTrue(manager.prepareProjectPromptDelivery("Create a project", reservation: reservation))
        XCTAssertEqual(manager.takeReadyProjectPrompt(expectedID: reservation), "Create a project")
        XCTAssertFalse(manager.hasProjectOpen)
        XCTAssertFalse(manager.hasDeferredProjectPrompt)
    }

    func testSnapshotPublicationRetainsTheSubmittedConversationOwner() {
        EditorAutomationRuntime.resetForTests()
        defer { EditorAutomationRuntime.resetForTests() }
        let submitted = ConversationManager()
        let otherWindow = ConversationManager()
        var observed: [String] = []
        EditorAutomationRuntime.ensureHeartbeatPublisher(owner: otherWindow) { observed.append("other") }
        EditorAutomationRuntime.markPromptSubmitStarted(owner: submitted)
        EditorAutomationRuntime.ensureHeartbeatPublisher(owner: submitted) { observed.append("submitted") }
        EditorAutomationRuntime.ensureHeartbeatPublisher(owner: otherWindow) { observed.append("other") }

        EditorAutomationRuntime.publishSnapshot()

        XCTAssertEqual(observed, ["submitted"])
        XCTAssertTrue(EditorAutomationRuntime.canPublishSnapshot(owner: submitted))
        XCTAssertFalse(EditorAutomationRuntime.canPublishSnapshot(owner: otherWindow))
        XCTAssertEqual(EditorAutomationRuntime.submittedOwnerID, String(describing: ObjectIdentifier(submitted)))
    }

    func testBindingCanCancelTheOldTurnWithoutRevivingAnExplicitlyStoppedPrompt() {
        let manager = ConversationManager()
        let beforeBinding = manager.executionGeneration
        var queued = PendingSystemIntegrationAction(
            action: .runAgentTask(prompt: "Explain the new folder", projectPath: "/tmp/new"),
            generation: beforeBinding
        )
        manager.isProcessing = true
        manager.configure(apiKey: "", workspace: Workspace(primaryPath: "/tmp/new"))
        XCTAssertNotEqual(manager.executionGeneration, beforeBinding)
        queued.carryAcrossBinding(from: beforeBinding, to: manager.executionGeneration)
        XCTAssertTrue(queued.isCurrent(generation: manager.executionGeneration))

        manager.cancelCurrentOperation()
        let afterStop = manager.executionGeneration
        queued.carryAcrossBinding(from: afterStop, to: UUID())
        XCTAssertFalse(queued.isCurrent(generation: afterStop))
    }

    func testAProjectWithoutChatsBeginsOneForAllItsWindows() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let service = ChatHistoryService(projectRoot: root, canonicalSessionLoader: { _ in [] }, retentionSweeper: { _, _ in
            throw NSError(domain: "unused-retention", code: 1)
        })
        service.loadInBackground()
        service.loadInBackground()
        await TestWait.until("the chat") { !service.conversations.isEmpty }
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(service.conversations.map(\.id), [service.activeConversationId])
    }

    func testRepeatedProjectConfigurationPreservesTheUnsavedFirstConversation() async {
        let reads = MutexBox(initialState: 0)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let service = ChatHistoryService(projectRoot: root, canonicalSessionLoader: { _ in
            reads.withLock { $0 += 1 }
            return []
        }, retentionSweeper: { _, _ in throw NSError(domain: "unused-retention", code: 1) })
        await service.load()
        let draft = service.createConversation(title: "First prompt awaiting canonical admission")

        await service.load()

        XCTAssertEqual(reads.withLock { $0 }, 1)
        XCTAssertEqual(service.activeConversationId, draft)
        XCTAssertEqual(service.conversations.map(\.id), [draft])
    }
}
