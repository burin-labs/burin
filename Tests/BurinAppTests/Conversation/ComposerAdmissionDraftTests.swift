import Foundation
import AppKit
import SwiftUI
import XCTest
import AcceptanceSupport
@testable import BurinCore
@testable import BurinApp

@MainActor
final class ComposerAdmissionDraftTests: XCTestCase {
    func testAutomationOnlySettlesThePromptAdmittedThroughEachComposer() async throws {
        defer {
            EditorAutomationRuntime.resetForTests()
            HooksService.shared.loadHooks(projectRoot: "", workspaceTrust: .untrusted)
        }
        for surface in [AdmissionComposerFixture.Surface.agent, .panel] {
            for blocked in [true, false] {
                let fixture = try AdmissionComposerFixture(surface: surface, window: .idle)
                defer { fixture.close() }
                let root = fixture.manager.projectRoot
                let settings = URL(fileURLWithPath: HooksEngine.projectSettingsPath(projectRoot: root))
                try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
                let command = blocked ? "echo automation-blocked >&2; exit 2" : "/usr/bin/true"
                let config = ["hooks": ["UserPromptSubmit": [["hooks": [["type": "command", "command": command]]]]]]
                try JSONSerialization.data(withJSONObject: config).write(to: settings)
                WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root)
                defer { WorkspaceTrustStore.shared.forget(projectRoot: root) }
                HooksService.shared.loadHooks(projectRoot: root, workspaceTrust: .trusted)
                HooksService.shared.resetTelemetry()
                let prompt = "Automation follow-up \(UUID().uuidString)"
                let prior = fixture.manager.executionGeneration
                await Task.yield()

                EditorAutomationRuntime.submitTurn(" \n\(prompt)\n ", freshRuntime: false, conversation: fixture.manager)
                XCTAssertNotEqual(fixture.manager.executionGeneration, prior, "the real composer must reach prompt admission")
                try await fixture.waitForIdle()

                let telemetry = try XCTUnwrap(HooksService.shared.telemetryByEvent[.userPromptSubmit])
                XCTAssertEqual(telemetry.firedCount, 1)
                XCTAssertEqual(telemetry.blockedCount, blocked ? 1 : 0)
                XCTAssertEqual(fixture.manager.entries.contains { $0.kind == .userMessage && $0.text == prompt }, !blocked)
                XCTAssertEqual(EditorAutomationRuntime.submittedTurnHasSettled(in: fixture.manager), !blocked)
                if !blocked {
                    XCTAssertTrue(fixture.manager.entries.contains { $0.kind == .assistantText && $0.text.contains("Automation fixture finished.") }, "the accepted prompt must reach the offline replay")
                    fixture.post(insert: "Different prompt", submit: true)
                    try await fixture.waitForIdle()
                    XCTAssertTrue(fixture.manager.entries.contains { $0.kind == .userMessage && $0.text == "Different prompt" })
                    XCTAssertFalse(EditorAutomationRuntime.submittedTurnHasSettled(in: fixture.manager), "another persisted prompt cannot settle the recorded generation")
                }
                EditorAutomationRuntime.resetForTests()
            }
        }
    }

    func testAgentComposerKeepsDraftWhilePreviousSubmissionIsBeingAdmitted() async throws {
        try await checkDraftDuringAdmission(surface: .agent)
    }

    func testPanelComposerKeepsDraftWhilePreviousSubmissionIsBeingAdmitted() async throws {
        try await checkDraftDuringAdmission(surface: .panel)
    }

    func testAgentComposerKeepsDraftWhileAttachedTaskIsStillRunning() async throws {
        try await checkDraftDuringAdmission(surface: .agent, window: .attachedBusy)
    }

    func testPanelComposerKeepsDraftWhileAttachedTaskIsStillRunning() async throws {
        try await checkDraftDuringAdmission(surface: .panel, window: .attachedBusy)
    }

    private func checkDraftDuringAdmission(
        surface: AdmissionComposerFixture.Surface,
        window: AdmissionComposerFixture.Window = .preparing
    ) async throws {
        let fixture = try AdmissionComposerFixture(surface: surface, window: window)
        defer { fixture.close() }
        await Task.yield()
        let draft = "Keep this next message \(UUID().uuidString)"
        fixture.post(insert: draft, submit: false)
        let draftAppeared = await fixture.waitForDraft(draft)
        XCTAssertTrue(draftAppeared, "the real mounted composer must contain the draft before submit")
        guard draftAppeared else { return }
        XCTAssertEqual(fixture.manager.admittingTurn, window == .preparing)
        XCTAssertEqual(fixture.manager.isProcessing, window == .attachedBusy)
        if window == .attachedBusy {
            XCTAssertNil(fixture.manager.runtimeState.activeExecutionState)
            XCTAssertEqual(fixture.manager.activeLocalAgentSession?.activeTaskID, "already-running")
        }
        XCTAssertTrue(fixture.manager.entries.contains { $0.text == AdmissionComposerFixture.previousReply })

        fixture.post(insert: nil, submit: true)
        try await Task.sleep(nanoseconds: 100_000_000)
        fixture.layout()

        XCTAssertTrue(fixture.containsDraft(draft), "a refused submission must keep the actual composer text")
        XCTAssertFalse(fixture.manager.entries.contains { $0.kind == .userMessage && $0.text == draft })
        XCTAssertEqual(fixture.manager.admittingTurn, window == .preparing)
        if window == .attachedBusy {
            XCTAssertEqual(fixture.manager.activeLocalAgentSession?.activeTaskID, "already-running")
        }
    }
}

/// A class of its own, because GitHub's Macs leave out the one above.
@MainActor
final class QuestionKeepsDraftTests: XCTestCase {
    func testTextWrittenWhileAQuestionTakesOnlyItsChoicesWaitsForTheAnswer() async throws {
        for surface in [AdmissionComposerFixture.Surface.agent, .panel] {
            let fixture = try AdmissionComposerFixture(surface: surface, window: .idle)
            defer { fixture.close() }
            let manager = fixture.manager
            let reply = Task {
                await manager.requestPlannerQuestion(AgentQuestionRequest(
                    question: "May I change files?", options: ["Change files", "Only answer"], yesOptions: ["Change files"]
                ))
            }
            await TestWait.until("the question") { manager.pendingPlannerQuestion != nil }
            let question = try XCTUnwrap(manager.pendingPlannerQuestion)
            let draft = "only look at src"
            fixture.post(insert: draft, submit: false)
            let appeared = await fixture.waitForDraft(draft)
            XCTAssertTrue(appeared)

            fixture.post(insert: nil, submit: true)
            try await Task.sleep(nanoseconds: 100_000_000)
            fixture.layout()
            XCTAssertTrue(fixture.containsDraft(draft), "the text must stay in the field")
            XCTAssertEqual(manager.pendingPlannerQuestion, question)

            manager.submitPlannerAnswer(entryID: question.id, answer: "Only answer")
            let answer = await reply.value
            XCTAssertEqual(answer, "Only answer")
            let before = manager.executionGeneration
            fixture.post(insert: nil, submit: true)
            await TestWait.until("the text sent") {
                fixture.layout()
                return !fixture.containsDraft(draft) && manager.executionGeneration != before
            }
        }
    }
}

@MainActor
private final class AdmissionComposerFixture {
    enum Surface { case agent, panel }
    enum Window { case idle, preparing, attachedBusy }
    static let previousReply = "The previous answer is visible."
    let manager: ConversationManager
    private let root: URL
    private let suite: String
    private let window: NSWindow
    private let host: NSHostingView<AnyView>

    init(surface: Surface, window submissionWindow: Window) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("composer-admission-\(UUID().uuidString)")
        suite = "ComposerAdmission-\(UUID().uuidString)"
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(TestUserDefaults.suite(suite))
        manager = ConversationManager(defaults: defaults, workspaceSideEffectsEnabled: false)
        manager.projectRoot = root.path
        manager.provider = LLMProviderInfo(providerName: "stub", modelId: "stub-model")
        var reply = ChatEntry(kind: .assistantText, text: Self.previousReply)
        reply.stream = .conversation
        manager.tree.append(entry: reply, parentId: nil)
        switch submissionWindow {
        case .idle:
            let path = root.appendingPathComponent("automation.jsonl")
            // Exercise composer admission with valid auxiliary JSON and the full Agent surface.
            let intent: [String: Any] = [
                "deliverable": "answer",
                "requires_workspace_write": false,
                "forbids_workspace_write": false,
                "should_use_read_only_agent": false,
                "confidence": 1.0,
                "language": "",
                "reasons": ["Offline composer admission fixture."],
                "execution_requirements": ["delegation": "unspecified", "parallelism": "unspecified"],
                "verification_profile": "none"
            ]
            let intentData = try JSONSerialization.data(withJSONObject: intent)
            let intentText = try XCTUnwrap(String(bytes: intentData, encoding: .utf8))
            let rows: [[String: Any]] = [
                ["schemaVersion": 1, "strictScopes": false],
                ["id": "intent", "scope": "burin.classify.task_intent", "consume": "sticky", "match": "*", "text": intentText],
                ["id": "auxiliary", "scope": "default", "consume": "sticky", "match": "*", "text": "ok"],
                ["id": "completion", "scope": "completion.judge", "consume": "sticky", "match": "*", "text": "{\"verdict\":\"done\",\"detail\":\"Finished.\"}"],
                ["id": "reply", "scope": "agent.main", "consume": "sticky", "match": "*", "text": "Automation fixture finished.\n\n##DONE##"]
            ]
            let lines = try rows.map { try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: $0), encoding: .utf8)) }
            try (lines.joined(separator: "\n") + "\n").write(to: path, atomically: true, encoding: .utf8)
            TestbenchRunSettingsStore.shared.configure(projectRoot: root.path)
            TestbenchRunSettingsStore.shared.setMockFixturePath(path.path)
            TestbenchRunSettingsStore.shared.setMode(.mock)
        case .preparing:
            // Prompt hooks reserve the inputs before beginMessageExecution marks processing.
            manager.admittingTurn = true
            manager.isProcessing = false
        case .attachedBusy:
            let endpoint = URL(string: "http://127.0.0.1:1")!
            manager.activeLocalAgentSession = ActiveLocalAgentSessionHandle(
                sessionID: "attached-session", baseURL: endpoint, apiKey: nil,
                client: LocalAgentServerClient(baseURL: endpoint, apiKey: nil),
                activeTaskID: "already-running"
            )
            manager.isProcessing = true
        }
        let sidebar = HarnOrchestratorSidebarStore()
        let content: AnyView
        switch surface {
        case .agent:
            content = AnyView(AgentModeView(conversation: manager, fileSystem: FileSystemModel(), harnSidebarStore: sidebar))
        case .panel:
            content = AnyView(LLMPanelView(conversation: manager, harnSidebarStore: sidebar, showsSideChatWorkspace: false))
        }
        host = NSHostingView(rootView: content)
        host.frame = NSRect(x: 0, y: 0, width: 720, height: 640)
        window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        layout()
    }

    func post(insert: String?, submit: Bool) {
        var info: [AnyHashable: Any] = [
            AssistiveCommandUserInfoKey.submit: submit,
            AssistiveCommandUserInfoKey.submitSynchronously: true,
            AssistiveCommandUserInfoKey.appendText: false
        ]
        if let insert { info[AssistiveCommandUserInfoKey.insertText] = insert }
        NotificationCenter.default.post(name: .focusAIChatInput, object: manager, userInfo: info)
    }

    func layout() { host.layoutSubtreeIfNeeded() }

    func waitForIdle() async throws {
        let generation = manager.executionGeneration
        // Admission hands agentTask to execution before its own task returns.
        // Await both owners; the CI process watchdog bounds a wedged runtime.
        for _ in 0..<2 {
            guard manager.admittingTurn || manager.isProcessing else { return }
            let task = try XCTUnwrap(manager.agentTask, "a busy composer must have an owning task")
            await task.value
            XCTAssertEqual(manager.executionGeneration, generation, "the wait must stay with the admitted turn")
        }
        XCTAssertFalse(manager.admittingTurn, "the admission task must release its reservation")
        XCTAssertFalse(manager.isProcessing, "the execution task must settle before the next submission")
    }

    func waitForDraft(_ draft: String) async -> Bool {
        for _ in 0..<100 {
            layout()
            if containsDraft(draft) { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    func containsDraft(_ draft: String) -> Bool {
        inputValues(in: host).contains(draft)
    }

    private func inputValues(in view: NSView) -> [String] {
        var values: [String] = []
        if let field = view as? NSTextField { values.append(field.stringValue) }
        if let field = view as? NSTextView { values.append(field.string) }
        return values + view.subviews.flatMap { inputValues(in: $0) }
    }

    func close() {
        manager.cancelCurrentOperation()
        manager.workspaceRuntime.retire()
        manager.activeLocalAgentSession = nil
        manager.isProcessing = false
        manager.admittingTurn = false
        window.contentView = nil
        window.orderOut(nil)
        if TestbenchRunSettingsStore.shared.projectRoot == root.path {
            TestbenchRunSettingsStore.shared.configure(projectRoot: nil)
        }
        TestUserDefaults.deleteSuite(named: suite)
        try? FileManager.default.removeItem(at: root)
    }
}
