import BurinCompanionKit
import BurinCore
import XCTest
@testable import BurinApp
import AcceptanceSupport

@MainActor
final class CompanionTargetTests: XCTestCase {
    func testDelayedActionsResolveTheNamedPaneAndClearedDraftNeverTargetsNewWork() {
        let defaults = TestUserDefaults.suite("CompanionTargetTests-\(UUID().uuidString)")!
        let first = ConversationManager(defaults: defaults)
        let second = ConversationManager(defaults: defaults)
        first.projectRoot = "/first"
        second.projectRoot = "/second"
        let workspaces = CompanionWorkspaces()
        workspaces.register(first)
        let oldDraft = first.companionTarget
        workspaces.register(second)
        XCTAssertTrue(workspaces.conversation(for: oldDraft) === first)
        first.representedSessionID = "canonical-first"
        XCTAssertTrue(workspaces.conversation(for: oldDraft) === first, "a live draft alias survives canonical adoption")
        XCTAssertTrue(workspaces.conversation(for: first.companionTarget) === first)
        first.projectRoot = "/first-worktree"
        XCTAssertEqual(first.companionTarget.projectID, "/first", "a runtime workspace change does not move the canonical journal")
        XCTAssertTrue(workspaces.conversation(for: oldDraft) === first)
        XCTAssertNil(workspaces.conversation(for: CompanionTarget(projectID: "/second", conversation: .session("canonical-first"))))
        first.clearConversation()
        XCTAssertNil(workspaces.conversation(for: oldDraft), "late draft controls must not hit the next task")
        XCTAssertTrue(workspaces.conversation(for: second.companionTarget) === second)
    }

    func testOnlyTheCanonicalAcknowledgementAcceptsTheNamedRequestAndStopRefusesUncommittedWork() {
        let defaults = TestUserDefaults.suite("CompanionTargetTests-\(UUID().uuidString)")!
        let manager = ConversationManager(defaults: defaults)
        let id = UUID()
        var receipts: [Bool] = []
        manager.pendingCanonicalAcceptance = (id, { receipts.append($0) })
        manager.completeCanonicalAcceptance(messageID: UUID(), accepted: true)
        XCTAssertTrue(receipts.isEmpty)
        manager.completeCanonicalAcceptance(messageID: id, accepted: true)
        manager.completeCanonicalAcceptance(messageID: id, accepted: true)
        XCTAssertEqual(receipts, [true])
        manager.pendingCanonicalAcceptance = (UUID(), { receipts.append($0) })
        manager.cancelCurrentOperation()
        XCTAssertEqual(receipts, [true, false])
    }

    func testAnOverviewFromBeforeTheCurrentPathRulesIsNotSent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("overview-\(UUID().uuidString)")
        let home = ProcessInfo.processInfo.environment["BURIN_HOME"]
        setenv("BURIN_HOME", root.appendingPathComponent("home").path, 1)
        defer {
            if let home { setenv("BURIN_HOME", home, 1) } else { unsetenv("BURIN_HOME") }
            try? FileManager.default.removeItem(at: root)
        }
        let project = root.appendingPathComponent("project")
        let overview = project.appendingPathComponent(".burin/architecture/atlas.json")
        try FileManager.default.createDirectory(at: overview.deletingLastPathComponent(), withIntermediateDirectories: true)

        try Data("{}".utf8).write(to: overview)
        let outdated = await CompanionWorkspaces.atlasSnapshot(projectRoot: project.path)
        XCTAssertEqual(outdated.detail, "This project has no atlas yet.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: overview.path))

        try Data("{}".utf8).write(to: overview)
        let current = await CompanionWorkspaces.atlasSnapshot(projectRoot: project.path)
        XCTAssertNotEqual(current.detail, outdated.detail, "an overview saved under these rules is read")
        XCTAssertTrue(FileManager.default.fileExists(atPath: overview.path))
    }

    func testRequestIdentityBindsExactBytesAndTarget() throws {
        let id = UUID().uuidString
        let target = CompanionTarget(projectID: "/first", conversation: .draft(UUID()))
        var submission = Submission(id: id, note: "keep the image", target: target, attachments: [])
        let original = try CompanionSubmissionRequest(submission).identity
        XCTAssertEqual(try CompanionSubmissionRequest(submission).identity, original)
        submission.note = "different input"
        XCTAssertNotEqual(try CompanionSubmissionRequest(submission).identity, original)
        submission.note = "keep the image"
        submission.target = CompanionTarget(projectID: "/second", conversation: target.conversation)
        XCTAssertNotEqual(try CompanionSubmissionRequest(submission).identity, original)
    }

    func testDelayedDelegateFramesCannotMutateStoppedOrReplacedTasks() async {
        let defaults = TestUserDefaults.suite("CompanionDelegateOwner-\(UUID())")!
        let manager = ConversationManager(defaults: defaults, workspaceSideEffectsEnabled: false)
        let delegate = IDEAgentDelegate(tree: manager.tree, manager: manager)
        delegate.agentDidReceiveNotice(.init(text: "current task", level: .info))
        await drainMainQueue()
        XCTAssertTrue(manager.entries.contains { $0.text == "current task" }, "a reached callback calibrates the owner check")
        manager.cancelCurrentOperation()
        let stoppedCount = manager.entries.count
        _ = delegate.agentDidCreateTextNode()
        delegate.agentDidFail(error: "late failure")
        delegate.agentDidUpdateProgress(.init(currentStep: 1, description: "late progress", startTime: Date()))
        await drainMainQueue()
        XCTAssertEqual(manager.entries.count, stoppedCount)
        XCTAssertNil(manager.agentProgress)
        let replacementDelegate = IDEAgentDelegate(tree: manager.tree, manager: manager)
        manager.clearConversation()
        replacementDelegate.agentDidFail(error: "old task failure")
        await drainMainQueue()
        XCTAssertTrue(manager.entries.isEmpty)
    }

    func testReplayedStopCannotCancelALaterExecutionInTheSameTask() {
        let defaults = TestUserDefaults.suite("CompanionStopOwner-\(UUID())")!
        let manager = ConversationManager(defaults: defaults, workspaceSideEffectsEnabled: false)
        manager.isProcessing = true
        let oldExecution = manager.executionGeneration
        XCTAssertTrue(manager.cancelCurrentOperation(ifExecutionID: oldExecution))
        manager.executionGeneration = UUID()
        manager.isProcessing = true
        XCTAssertFalse(manager.cancelCurrentOperation(ifExecutionID: oldExecution))
        XCTAssertTrue(manager.isProcessing, "the observed old execution never stops a later one")
        XCTAssertTrue(manager.cancelCurrentOperation(ifExecutionID: manager.executionGeneration))
        XCTAssertFalse(manager.isProcessing)
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
