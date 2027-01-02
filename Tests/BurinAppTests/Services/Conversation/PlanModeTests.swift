import XCTest
import SwiftUI
import AcceptanceSupport
import BurinCore
@testable import BurinApp

@MainActor
final class PlanModeTests: XCTestCase {
    private let planJSON = """
    {
      "mode": "fast_execute",
      "direction": "Add per-IP rate limiting.",
      "targets": ["Sources/BurinCore/Tools/CoreToolExecutor.swift"],
      "grounding": [{"path": "Sources/BurinCore/Tools/CoreToolExecutor.swift", "role": "anchor", "why": "request handling lives here"}],
      "tasks": ["Find the request entry point", "Add a limiter", "Test the limit path"],
      "verification": ["swift test --filter BurinCoreTests"],
      "ready": true
    }
    """

    func testPlanModeInitialState() {
        let manager = ConversationManager()
        XCTAssertFalse(manager.isPlanMode)
        XCTAssertNil(manager.pendingPlannerQuestion)
    }

    func testChatModeDefaultIsAgent() {
        let manager = ConversationManager()
        XCTAssertEqual(manager.chatMode, .agent)
    }

    func testChatModeSwitchToAskClearsPlanMode() {
        let manager = ConversationManager()
        manager.chatMode = .plan
        XCTAssertTrue(manager.isPlanMode)
        manager.chatMode = .ask
        XCTAssertFalse(manager.isPlanMode)
    }

    func testChatModeAccentColorsDiffer() {
        // Each mode should have a distinct accent color
        let agentColor = ChatMode.agent.accentColor
        let planColor = ChatMode.plan.accentColor
        let askColor = ChatMode.ask.accentColor

        XCTAssertNotEqual(agentColor, planColor, "Agent and Plan should have different accent colors")
        XCTAssertNotEqual(planColor, askColor, "Plan and Ask should have different accent colors")
        XCTAssertNotEqual(agentColor, askColor, "Agent and Ask should have different accent colors")
    }

    func testChatModeIcons() {
        XCTAssertEqual(ChatMode.agent.icon, "hammer")
        XCTAssertEqual(ChatMode.plan.icon, "map")
        XCTAssertEqual(ChatMode.ask.icon, "questionmark.bubble")
    }

    func testPlanModeShowsPlainWordsAndHidesUnknownModes() throws {
        func plan(mode: String) throws -> PlannerPlan {
            let json = "{\"mode\":\"\(mode)\",\"direction\":\"d\",\"targets\":[],\"grounding\":[],\"tasks\":[\"t\"],\"verification\":[],\"ready\":true}"
            return try XCTUnwrap(PlannerPlanParser.parse(json))
        }
        XCTAssertEqual(try plan(mode: "fast_execute").modeLabel, "Quick change")
        XCTAssertEqual(try plan(mode: "plan_then_execute").modeLabel, "Planned change")
        XCTAssertNil(try plan(mode: "something_internal").modeLabel)
    }

    /// A change request keeps the plan out of the bubble: the bubble is the
    /// person's words and the plan rides the typed input.
    func testPlanChangeRequestCarriesPlanAsTypedInput() throws {
        let manager = ConversationManager()
        manager.provider = LLMProviderInfo(providerName: "stub", modelId: "stub-model")
        manager.chatMode = .plan
        let id = manager.tree.append(entry: ChatEntry(kind: .plannerPlan, text: planJSON), parentId: nil)
        defer { manager.agentTask?.cancel() }

        manager.askForPlannerPlanChanges(entryID: id, changeRequest: "Also cover the burst path")

        let turn = try XCTUnwrap(manager.acceptedAssistantTurn)
        guard case .revision(let plan) = try XCTUnwrap(turn.planHandoff) else { return XCTFail("no plan under revision") }
        XCTAssertEqual(plan.asDict?["direction"], .string("Add per-IP rate limiting."))
        XCTAssertEqual(turn.task, "Also cover the burst path")
        XCTAssertFalse(turn.approvedPlan)
    }

    /// A change request that starts with a slash is still the person's words:
    /// it reaches the planner instead of running a built-in command.
    func testPlanChangeRequestStartingWithSlashStillStartsATurn() throws {
        let manager = ConversationManager()
        manager.provider = LLMProviderInfo(providerName: "stub", modelId: "stub-model")
        manager.chatMode = .plan
        let id = manager.tree.append(entry: ChatEntry(kind: .plannerPlan, text: planJSON), parentId: nil)
        defer { manager.agentTask?.cancel() }

        manager.askForPlannerPlanChanges(entryID: id, changeRequest: "/undo the limiter and use a token bucket")

        let turn = try XCTUnwrap(manager.acceptedAssistantTurn, "the slash-led request never started a turn")
        XCTAssertEqual(turn.task, "/undo the limiter and use a token bucket")
        XCTAssertNotNil(turn.planHandoff)
    }

    /// The approved plan reaches the pipeline as typed input and the
    /// transcript shows no user bubble for the approval.
    func testApprovalCarriesPlanAsTypedInputAndShowsNoUserBubble() async throws {
        let manager = ConversationManager()
        manager.provider = LLMProviderInfo(providerName: "stub", modelId: "stub-model")
        manager.chatMode = .plan
        let id = manager.tree.append(entry: ChatEntry(kind: .plannerPlan, text: planJSON), parentId: nil)
        defer { manager.agentTask?.cancel() }

        manager.approvePlannerPlan(entryID: id)

        let turn = try XCTUnwrap(manager.acceptedAssistantTurn)
        guard case .approved(let plan) = try XCTUnwrap(turn.planHandoff) else { return XCTFail("approval carried no plan") }
        let document = try XCTUnwrap(plan.asDict)
        XCTAssertEqual(document["tasks"]?.asList?.count, 3)
        XCTAssertTrue(turn.approvedPlan)
        manager.isProcessing = true
        let input = manager.runtimePipelineInputPayload(model: ModelRegistry.shared.selectedModel)
        XCTAssertEqual(input["approved_plan_document"]?.asDict?["direction"], .string("Add per-IP rate limiting."))

        var approvalEntry: ChatEntry?
        for _ in 0..<200 where approvalEntry == nil {
            approvalEntry = manager.entries.first { $0.kind == .userMessage }
            if approvalEntry == nil { try await Task.sleep(nanoseconds: 25_000_000) }
        }
        let entry = try XCTUnwrap(approvalEntry, "the approval turn never reached the transcript model")
        XCTAssertEqual(entry.text, "Execute the approved plan.")
        XCTAssertFalse(entry.text.contains("direction"))
        XCTAssertFalse(
            LLMPanelView.panelShows(entry, isProcessing: false, hasPipelineTrace: false, debugMode: true),
            "the approval must not render as a user bubble"
        )
        XCTAssertFalse(manager.entries.contains { $0.origin == .ideUser && $0.kind == .userMessage })
    }

    func testPlannerPlanParserAcceptsQModePlanShape() {
        let plan = PlannerPlanParser.parse(planJSON)

        XCTAssertEqual(plan?.direction, "Add per-IP rate limiting.")
        XCTAssertEqual(plan?.targets, ["Sources/BurinCore/Tools/CoreToolExecutor.swift"])
        XCTAssertEqual(plan?.tasks.count, 3)
        XCTAssertEqual(plan?.grounding.first?.path, "Sources/BurinCore/Tools/CoreToolExecutor.swift")
        XCTAssertEqual(plan?.verification, ["swift test --filter BurinCoreTests"])
        XCTAssertEqual(plan?.ready, true)
    }

    func testRecordPlannerPlanPromotesRawAssistantJSONToPlanEntry() {
        let manager = ConversationManager()
        manager.chatMode = .plan
        manager.tree.append(entry: ChatEntry(kind: .assistantText, text: planJSON), parentId: nil)

        XCTAssertTrue(manager.recordPlannerPlanIfNeeded(from: planJSON))

        XCTAssertEqual(manager.entries.last?.kind, .plannerPlan)
        XCTAssertEqual(manager.entries.last?.text, planJSON.trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertEqual(manager.entries.count, 1)
    }

    func testFinalizePlannerPlanUsesHostSetResultText() {
        let manager = ConversationManager()
        manager.chatMode = .plan
        manager.pipelineResultText = planJSON

        manager.finalizePlannerPlanIfNeeded()

        XCTAssertEqual(manager.entries.last?.kind, .plannerPlan)
        XCTAssertEqual(manager.entries.last?.text, planJSON.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func testPlannerQuestionContinuationRecordsAnswer() async {
        let manager = ConversationManager()

        let pendingAnswer = Task { @MainActor in
            await manager.requestPlannerQuestion(AgentQuestionRequest(question: "Which store should enforce the limit?", type: "planner:abc"))
        }
        await Task.yield()

        let question = manager.pendingPlannerQuestion
        XCTAssertNotNil(question)
        XCTAssertEqual(manager.entries.last?.kind, .plannerQuestion)
        XCTAssertEqual(manager.entries.last?.text, "Which store should enforce the limit?")

        manager.submitPlannerAnswer(entryID: question?.id ?? UUID(), answer: "Redis")
        let answer = await pendingAnswer.value

        XCTAssertEqual(answer, "Redis")
        XCTAssertNil(manager.pendingPlannerQuestion)
        XCTAssertEqual(manager.entries.last?.toolResult, "Redis")
    }

    func testASkippedOrStoppedQuestionHasNoAnswer() async throws {
        for stop in [false, true] {
            let manager = ConversationManager()
            let pendingAnswer = Task { @MainActor in
                await manager.requestPlannerQuestion(AgentQuestionRequest(question: "Delete the folder?", type: "approval"))
            }
            await Task.yield()
            let question = try XCTUnwrap(manager.pendingPlannerQuestion)

            if stop {
                manager.cancelCurrentOperation()
            } else {
                manager.submitPlannerAnswer(entryID: question.id, answer: nil)
                XCTAssertEqual(manager.entries.last?.toolResult, "Skipped")
            }

            let answer = await pendingAnswer.value
            XCTAssertNil(answer, "stop: \(stop)")
            XCTAssertNil(manager.pendingPlannerQuestion)
        }
    }

    /// An open question is the person's turn: nothing counts or says that Burin
    /// thinks. After Stop the card says so and can no longer be answered.
    func testAnOpenQuestionShowsNoProgressAndAStoppedOneSaysNoAnswer() async throws {
        AccessibilityProbe.enable(for: self)
        let pane = try MountedAssistantPane(messageCount: 2)
        defer { pane.close() }
        let manager = pane.manager
        func ask() -> Task<String?, Never> {
            Task { @MainActor in
                await manager.requestPlannerQuestion(AgentQuestionRequest(question: "Use it?", options: ["Allow", "Not now"]))
            }
        }
        func words() -> String {
            pane.settle()
            return AccessibilityProbe.texts(in: pane.host, inside: pane.window.frame).joined(separator: "\n")
        }
        manager.isProcessing = true
        await TestWait.until("the progress row", limit: 10, lastSeen: words()) { words().contains("Thinking…") }

        let answered = ask()
        await TestWait.until("the question without progress", limit: 10, lastSeen: words()) {
            let words = words()
            return words.contains("Not now") && !words.contains("Thinking…")
        }
        XCTAssertFalse(words().contains(L10n.Chat.noAnswer))

        let question = try XCTUnwrap(manager.pendingPlannerQuestion)
        manager.submitPlannerAnswer(entryID: question.id, answer: "Allow")
        _ = await answered.value
        await TestWait.until("the progress row again", limit: 10, lastSeen: words()) { words().contains("Thinking…") }

        let stopped = ask()
        await TestWait.until("the second question", limit: 10, lastSeen: words()) { words().contains("Not now") }
        manager.cancelCurrentOperation()
        _ = await stopped.value
        await TestWait.until("no answer and no buttons", limit: 10, lastSeen: words()) {
            let words = words()
            return words.contains(L10n.Chat.noAnswer) && !words.contains("Not now")
        }
    }

    /// A question that says which options mean yes takes those options only:
    /// its card offers no other way to answer, and other text does not count.
    func testAQuestionThatNamesItsYesTakesOnlyItsOptions() async throws {
        let manager = ConversationManager()
        for yes in [["Allow"], []] {
            let reply = Task { @MainActor in
                await manager.requestPlannerQuestion(AgentQuestionRequest(
                    question: "Use it?", options: ["Allow", "Not now"], yesOptions: yes
                ))
            }
            await TestWait.until("the question") { manager.pendingPlannerQuestion != nil }
            let entry = try XCTUnwrap(manager.entries.last)
            let card = NSHostingView(rootView: PlannerQuestionBubbleView(entry: entry, isPending: true, onSubmit: { _ in }, onSkip: {}))
            card.frame = CGRect(x: 0, y: 0, width: 360, height: 260)
            let window = NSWindow(contentRect: card.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = card
            defer { window.close() }
            AccessibilityProbe.enable()
            card.layoutSubtreeIfNeeded()
            XCTAssertFalse(AccessibilityProbe.elements("Not now", in: card).isEmpty)
            XCTAssertEqual(AccessibilityProbe.elements("Skip", in: card).isEmpty, !yes.isEmpty)

            if !yes.isEmpty {
                manager.submitPlannerAnswer(entryID: entry.id, answer: nil)
                XCTAssertNotNil(manager.pendingPlannerQuestion)
            }

            manager.submitPlannerAnswer(entryID: entry.id, answer: "yes please")
            XCTAssertEqual(manager.pendingPlannerQuestion == nil, yes.isEmpty)
            manager.submitPlannerAnswer(entryID: entry.id, answer: "Not now")
            let answer = await reply.value
            XCTAssertEqual(answer, yes.isEmpty ? "yes please" : "Not now")
        }
    }

    func testPlannerQuestionAnswerPlanApproveFlow() async throws {
        let manager = ConversationManager()
        manager.chatMode = .plan

        let pendingAnswer = Task { @MainActor in
            await manager.requestPlannerQuestion(AgentQuestionRequest(question: "Which backing store?", type: "planner:rate-limit"))
        }
        await Task.yield()
        let questionID = try XCTUnwrap(manager.pendingPlannerQuestion?.id)
        XCTAssertEqual(manager.entries.last?.kind, .plannerQuestion)

        manager.submitPlannerAnswer(entryID: questionID, answer: "Redis")
        let answer = await pendingAnswer.value
        XCTAssertEqual(answer, "Redis")
        XCTAssertEqual(manager.entries.last?.toolResult, "Redis")

        manager.pipelineResultText = planJSON
        manager.finalizePlannerPlanIfNeeded()
        let planID = try XCTUnwrap(manager.entries.last?.id)
        XCTAssertEqual(manager.entries.last?.kind, .plannerPlan)

        manager.approvePlannerPlan(entryID: planID)
        // Phase 5 (#411): approval flips to agent mode and the next
        // user message carries the approved plan body — the
        // `approvedPlanForExecution` / `isExecutingApprovedPlan`
        // bookkeeping was retired with `mode/plan-and-execute`.
        XCTAssertEqual(manager.chatMode, .agent)
    }

    func testApprovePlannerPlanPromotesPlanIntoExecutionState() {
        let manager = ConversationManager()
        manager.chatMode = .plan
        let id = manager.tree.append(entry: ChatEntry(kind: .plannerPlan, text: planJSON), parentId: nil)

        manager.approvePlannerPlan(entryID: id)

        XCTAssertFalse(manager.isPlanMode)
        XCTAssertEqual(manager.chatMode, .agent)
        XCTAssertEqual(manager.tree.nodes[id]?.entry.toolResult, "approved")
    }

    func testDiscardPlannerPlanMarksCardAndClearsPlanState() {
        let manager = ConversationManager()
        manager.chatMode = .plan
        let id = manager.tree.append(entry: ChatEntry(kind: .plannerPlan, text: planJSON), parentId: nil)

        manager.discardPlannerPlan(entryID: id)

        XCTAssertFalse(manager.isPlanMode)
        XCTAssertEqual(manager.tree.nodes[id]?.entry.toolResult, "discarded")
    }

    func testRecordEmittedPlanLandsAsPlannerPlanEntry() {
        // #411: the unified-loop `emit_plan` host capability hands the
        // structured plan + raw JSON to the IDE delegate; the
        // ConversationManager canonicalizes it and surfaces it as a
        // `plannerPlan` ChatEntry the existing PlannerPlanCard renders.
        let manager = ConversationManager()
        manager.chatMode = .plan
        let payload: [String: Any] = [
            "mode": "fast_execute",
            "direction": "Add per-IP rate limiting.",
            "targets": ["Sources/BurinCore/Tools/CoreToolExecutor.swift"],
            "tasks": ["Find the request entry point", "Add a limiter"],
            "verification": ["swift test --filter BurinCoreTests"],
            "ready": true
        ]

        manager.recordEmittedPlan(plan: payload, rawText: planJSON)

        XCTAssertEqual(manager.entries.last?.kind, .plannerPlan)
        let parsed = PlannerPlanParser.parse(manager.entries.last?.text ?? "")
        XCTAssertEqual(parsed?.direction, "Add per-IP rate limiting.")
        XCTAssertEqual(parsed?.targets, ["Sources/BurinCore/Tools/CoreToolExecutor.swift"])
        XCTAssertEqual(parsed?.ready, true)
    }

    func testRecordEmittedPlanUpdatesActiveDayPlanStatus() {
        let manager = ConversationManager()
        let root = URL(fileURLWithPath: "/tmp/repo", isDirectory: true)
        manager.activeDayPlan = DayPlan(
            objective: "Ship",
            items: [
                DayPlanItem(
                    id: "s1",
                    root: root,
                    fileScope: [],
                    riskClass: .low,
                    dependencies: [],
                    estimatedCostClass: .cheap,
                    summary: "Stage 1"
                )
            ],
            generatedAt: Date(timeIntervalSince1970: 1)
        )

        manager.recordEmittedPlan(
            plan: ["id": "s1", "status": "completed"],
            rawText: #"{"id":"s1","status":"completed"}"#
        )

        XCTAssertEqual(manager.activeDayPlan?.items.first?.status, .completed)
        XCTAssertFalse(manager.entries.contains { $0.kind == .plannerPlan })
    }

    func testDayPlanLedgerItemsPreferOpenActiveDayPlanItems() {
        let manager = ConversationManager()
        let root = URL(fileURLWithPath: "/tmp/repo", isDirectory: true)
        manager.activeDayPlan = DayPlan(
            objective: "Ship",
            items: [
                DayPlanItem(
                    id: "s1",
                    root: root,
                    fileScope: ["Sources/App.swift"],
                    riskClass: .high,
                    dependencies: [],
                    estimatedCostClass: .expensive,
                    status: .inProgress,
                    summary: "Finish the app surface"
                ),
                DayPlanItem(
                    id: "s2",
                    root: root,
                    fileScope: [],
                    riskClass: .low,
                    dependencies: [],
                    estimatedCostClass: .cheap,
                    status: .completed,
                    summary: "Already done"
                )
            ],
            generatedAt: Date(timeIntervalSince1970: 1)
        )
        manager.tree.append(entry: ChatEntry(kind: .plannerPlan, text: planJSON), parentId: nil)

        let items = manager.dayPlanLedgerItems()

        XCTAssertEqual(items.map(\.id), ["s1"])
        XCTAssertEqual(items.first?.kind, "active_day_plan_item")
        XCTAssertEqual(items.first?.title, "Finish the app surface")
        XCTAssertTrue(items.first?.summary?.contains("status=in_progress") == true)
        XCTAssertTrue(items.first?.summary?.contains("files=Sources/App.swift") == true)
    }

    func testDayPlanLedgerItemsFallBackToOpenPlannerPlanTasks() {
        let manager = ConversationManager()
        manager.tree.append(entry: ChatEntry(kind: .plannerPlan, text: planJSON), parentId: nil)

        let items = manager.dayPlanLedgerItems(limit: 2)

        XCTAssertEqual(items.map(\.id), ["planner-1", "planner-2"])
        XCTAssertEqual(items.map(\.title), ["Find the request entry point", "Add a limiter"])
        XCTAssertEqual(items.first?.scope, "Sources/BurinCore/Tools/CoreToolExecutor.swift")
        XCTAssertEqual(items.first?.kind, "planner_task")
        XCTAssertEqual(items.first?.summary, "Add per-IP rate limiting.")
    }
}
