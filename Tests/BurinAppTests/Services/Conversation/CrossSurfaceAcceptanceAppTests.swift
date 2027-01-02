import AcceptanceSupport
import BurinCore
import SwiftUI
import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
final class CrossSurfaceAcceptanceAppTests: XCTestCase {
    func testIDEToolLifecycleScenariosRenderFromCanonicalTranscriptStore() throws {
        let spec = try CrossSurfaceAcceptanceSpec.load(anchorFilePath: #filePath)
        let scenarios = spec.supportedScenarios(surface: "ide", behavior: "tool_lifecycle")

        XCTAssertFalse(scenarios.isEmpty)
        for scenario in scenarios {
            let store = TranscriptStore()
            let router = TranscriptACPRouter(store: store)

            for event in scenario.events where event.type.hasPrefix("tool_call") {
                router.route(updateType: event.type, envelope: try XCTUnwrap(event.envelope))
            }

            let id = try XCTUnwrap(scenario.expected.string("tool_call_id"), scenario.id)
            let entry = try XCTUnwrap(store.toolCall(for: id), scenario.id)
            let view = AgentToolCallView(entry: entry)
            let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
            let toolName = try XCTUnwrap(scenario.expected.string("tool_name"), scenario.id)

            XCTAssertTrue(
                texts.contains { $0.localizedCaseInsensitiveContains(toolName) },
                "IDE tool view should render \(scenario.id) from the canonical transcript; got \(texts)"
            )
            if let handleID = scenario.expected.string("handle_id") {
                XCTAssertTrue(texts.contains(handleID), "long-running command handle should render")
            }
        }
    }

    func testIDEPlanApprovalScenarioPromotesAgentMode() throws {
        let scenario = try CrossSurfaceAcceptanceSpec
            .load(anchorFilePath: #filePath)
            .scenario(id: "plan_approval")
        let plan = try XCTUnwrap(scenario.plan)
        let manager = ConversationManager()
        manager.chatMode = .plan

        manager.recordEmittedPlan(plan: plan.mapValues(jsonObject), rawText: "acceptance plan")
        let entryID = try XCTUnwrap(manager.entries.last?.id)
        manager.approvePlannerPlan(entryID: entryID)

        XCTAssertEqual(manager.chatMode.rawValue.lowercased(), scenario.expected.string("approved_next_mode"))
        XCTAssertEqual(manager.tree.nodes[entryID]?.entry.toolResult, "approved")
    }

    func testIDESupervisionScenarioRendersTranscriptRow() throws {
        let scenario = try CrossSurfaceAcceptanceSpec
            .load(anchorFilePath: #filePath)
            .scenario(id: "approval_request")
        let event = try XCTUnwrap(scenario.supervisionEvent)
        let store = TranscriptStore()
        store.apply(.appendSupervisionEvent(SupervisionEventEntry(
            rawKind: try XCTUnwrap(event.string("kind")),
            toolName: try XCTUnwrap(event.string("tool_name")),
            toolCallId: event.string("tool_call_id"),
            reason: try XCTUnwrap(event.string("reason")),
            labels: event.stringArray("labels")
        )))

        let view = TranscriptView(
            transcript: store,
            entries: [],
            isProcessing: false,
            pipelineTrace: nil,
            showsActivityWhileProcessing: false,
            showsWelcome: false,
            rowSpacing: 4,
            contentPadding: EdgeInsets(),
            includeEntry: { _ in true },
            welcomeContent: { EmptyView() },
            messageContent: { _ in EmptyView() },
            toolCallGroupContent: { _, _ in EmptyView() },
            compositionRunContent: { _ in EmptyView() },
            supervisionEventContent: { event in
                Text("\(event.kind.rawValue):\(event.toolName):\(event.reason)")
            },
            handoffEventContent: { _ in EmptyView() },
            subagentSuspensionContent: { _ in EmptyView() },
            channelEmitContent: { _ in EmptyView() },
            channelMatchContent: { _ in EmptyView() },
            drainDecisionContent: { _ in EmptyView() },
            projectionContent: { _ in EmptyView() },
            compactionContent: { _ in EmptyView() },
            reminderContent: { _ in EmptyView() },
            progressContent: { EmptyView() },
            activityContent: { _ in EmptyView() }
        )
        let texts = try view.rowStack.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        let reasonNeedle = try XCTUnwrap(scenario.expected.string("reason_contains"))
        let kindNeedle = try XCTUnwrap(scenario.expected.string("supervision_kind"))

        XCTAssertTrue(texts.contains { $0.contains(reasonNeedle) })
        XCTAssertTrue(texts.contains { $0.contains(kindNeedle) })
    }

    func testIDEMidTurnSteeringScenarioMatchesTUIWiring() throws {
        let scenario = try CrossSurfaceAcceptanceSpec
            .load(anchorFilePath: #filePath)
            .scenario(id: "mid_turn_steering")
        let ide = try XCTUnwrap(scenario.support(surface: "ide"))
        let tui = try XCTUnwrap(scenario.support(surface: "tui-interactive"))

        XCTAssertEqual(ide.status, .supported)
        XCTAssertEqual(ide.assertions, ["session_inject_steer_request", "agent_event_banner"])
        XCTAssertEqual(ide.assertions, tui.assertions, "IDE must claim the same seams as TUI")
        XCTAssertNil(ide.ownerIssue)
    }

    func testIDEMidTurnSteeringAppendsUserMessageAndAcknowledgmentBanner() throws {
        let manager = ConversationManager()
        manager.provider = LLMProviderInfo(providerName: "stub", modelId: "stub-model")
        manager.isProcessing = true
        let baselineEntryCount = manager.entries.count
        let guidance = "Keep the change limited to the greeting helper."

        // A starting run has not advertised an injectable prompt. Its
        // composer is disabled and a stale submission must not claim that
        // the agent received guidance.
        manager.runtimeState.activeExecutionState = .localStarting
        XCTAssertFalse(manager.canSteerActiveRun)
        manager.sendMessage(guidance)
        XCTAssertEqual(manager.entries.count, baselineEntryCount)

        // Exercise the failure path after readiness was advertised but the
        // bridge disappeared before the submission. The real ready-to-inject
        // wire path is covered by AgentModeComposerSteeringTests.
        manager.runtimeState.activeExecutionState = .local
        XCTAssertTrue(manager.canSteerActiveRun)
        manager.sendMessage(guidance)

        let appended = manager.entries.suffix(from: baselineEntryCount)
        XCTAssertEqual(appended.count, 2, "steering should append the user turn and one activity acknowledgment")
        let user = try XCTUnwrap(appended.first)
        XCTAssertEqual(user.kind, .userMessage)
        XCTAssertEqual(user.text, guidance)
        XCTAssertEqual(user.origin, .ideUser)
        XCTAssertEqual(user.stream, .conversation)
        // The bubble is seeded as `.pending` synchronously, then flips to
        // `.failed` immediately on the no-bridge fast path so the UI can
        // distinguish "queued and pending acknowledgment" from "won't
        // ever land because there's no agent attached" in a single
        // tick. The "Added to the transcript…" acknowledgment above is
        // the user-visible counterpart of `.failed` here.
        XCTAssertEqual(user.injectState, .failed)
        XCTAssertEqual(user.injectMessageId, user.id.uuidString, "the bubble id is the wire messageId")

        let acknowledgment = try XCTUnwrap(appended.last)
        XCTAssertEqual(acknowledgment.kind, .assistantText)
        XCTAssertEqual(acknowledgment.origin, .system)
        XCTAssertEqual(acknowledgment.stream, .activity)
        // No active VM bridge in the test, so the not-ready acknowledgment fires.
        XCTAssertTrue(acknowledgment.text.contains("steering"))
    }

    /// A running turn holds the session's run, so `/goal set` waits to be
    /// written. The turn still hears the new objective now, as a steer.
    func testIDEGoalSetDuringATurnSteersAndWaitsForTheTurnToSave() throws {
        let manager = ConversationManager()
        manager.provider = LLMProviderInfo(providerName: "stub", modelId: "stub-model")
        manager.isProcessing = true
        manager.runtimeState.activeExecutionState = .local
        let baselineEntryCount = manager.entries.count

        manager.sendMessage("/goal set report only the test result --verify make test")
        manager.sendMessage("/goal clear")

        let users = manager.entries.suffix(from: baselineEntryCount).filter { $0.kind == .userMessage }
        XCTAssertEqual(users.map(\.text), ["report only the test result"], "only a set has a steer form")
        XCTAssertEqual(
            manager.deferredSessionGoalCommands.map(\.args),
            [["set", "report", "only", "the", "test", "result", "--verify", "make", "test"], ["clear"]]
        )

        manager.isProcessing = false
        XCTAssertTrue(manager.deferredSessionGoalCommands.isEmpty, "the turn's end writes them")
    }

    func testReconcileDeliveredUserMessageFlipsPendingBubbleToDelivered() throws {
        let manager = ConversationManager()
        manager.provider = LLMProviderInfo(providerName: "stub", modelId: "stub-model")
        // Append a pending injected bubble by hand to simulate the path
        // where a steer went out under this messageId.
        var entry = ChatEntry(kind: .userMessage, text: "Keep the change limited to the greeting helper.")
        entry.origin = .ideUser
        entry.stream = .conversation
        entry.injectMessageId = "msg-42"
        entry.injectState = .pending
        let bubbleId = manager.tree.append(entry: entry, parentId: nil)

        let reconciled = manager.reconcileDeliveredUserMessage(
            messageId: "msg-42",
            content: "Keep the change limited to the final helper."
        )
        XCTAssertTrue(reconciled, "reconciliation should find and flip the pending bubble")

        let node = try XCTUnwrap(manager.tree.nodes[bubbleId])
        XCTAssertEqual(node.entry.injectState, .delivered)
        XCTAssertEqual(node.entry.injectMessageId, "msg-42")
        XCTAssertEqual(node.entry.text, "Keep the change limited to the final helper.")
    }

    func testReconcileDeliveredUserMessageReturnsFalseForUnknownMessageId() throws {
        let manager = ConversationManager()
        // No pending bubble for `msg-ghost` — reconciliation should
        // short-circuit so the delegate can decide whether to append a
        // crash-recovery bubble.
        XCTAssertFalse(manager.reconcileDeliveredUserMessage(messageId: "msg-ghost"))
    }

    func testIDEPendingSteerControlsMarkUnavailableBridgeAsFailed() throws {
        let manager = ConversationManager()
        var replaceEntry = ChatEntry(kind: .userMessage, text: "replace me")
        replaceEntry.injectMessageId = "msg-replace"
        replaceEntry.injectState = .pending
        let replaceId = manager.tree.append(entry: replaceEntry, parentId: nil)

        manager.replacePendingUserMessage(entryId: replaceId, content: "replacement")

        let replaced = try XCTUnwrap(manager.tree.nodes[replaceId]?.entry)
        XCTAssertEqual(replaced.text, "replace me")
        XCTAssertEqual(replaced.injectMessageId, "msg-replace")
        XCTAssertEqual(replaced.injectState, .failed)

        var revokeEntry = ChatEntry(kind: .userMessage, text: "revoke me")
        revokeEntry.injectMessageId = "msg-revoke"
        revokeEntry.injectState = .pending
        let revokeId = manager.tree.append(entry: revokeEntry, parentId: nil)

        manager.withdrawPendingUserMessage(entryId: revokeId)

        let revoked = try XCTUnwrap(manager.tree.nodes[revokeId]?.entry)
        XCTAssertEqual(revoked.injectMessageId, "msg-revoke")
        XCTAssertEqual(revoked.injectState, .failed)
    }

    func testIDESteeringControlSummariesExposePendingSteersAndActiveToolCalls() throws {
        let manager = ConversationManager()
        var pendingEntry = ChatEntry(kind: .userMessage, text: "Stop before writing generated files")
        pendingEntry.injectMessageId = "msg-pending"
        pendingEntry.injectState = .pending
        manager.tree.append(entry: pendingEntry, parentId: nil)

        var deliveredEntry = ChatEntry(kind: .userMessage, text: "Already delivered")
        deliveredEntry.injectMessageId = "msg-delivered"
        deliveredEntry.injectState = .delivered
        manager.tree.append(entry: deliveredEntry, parentId: nil)

        manager.transcriptStore.apply(.beginToolCall(
            toolCallId: "tool-active",
            name: "run",
            kind: .execute,
            lifecycle: .executing,
            startedAt: Date()
        ))
        manager.transcriptStore.apply(.beginToolCall(
            toolCallId: "tool-finished",
            name: "search",
            kind: .search,
            lifecycle: .completed,
            startedAt: Date()
        ))

        XCTAssertEqual(manager.pendingSteeringEntries.map(\.text), ["Stop before writing generated files"])
        XCTAssertEqual(manager.activeCancellableToolCalls.map(\.id), ["tool-active"])
    }

    func testIDEQuickSteerWithoutBridgeKeepsUserOriginAndMarksFailed() throws {
        let manager = ConversationManager()

        manager.sendQuickSteer(
            body: "Stop before the next tool dispatch.",
            mode: .interruptImmediate
        )

        let userEntry = try XCTUnwrap(manager.entries.first)
        XCTAssertEqual(userEntry.kind, .userMessage)
        XCTAssertEqual(userEntry.origin, .ideUser)
        XCTAssertEqual(userEntry.text, "Stop before the next tool dispatch.")
        XCTAssertEqual(userEntry.injectState, .failed)
        XCTAssertTrue(manager.pendingSteeringReminders.isEmpty)

        let notice = try XCTUnwrap(manager.entries.last)
        XCTAssertEqual(notice.origin, .system)
        XCTAssertEqual(notice.stream, .activity)
        XCTAssertTrue(notice.text.contains("not ready for steering"))
    }

    func testIDEQuickSteerDeliverNowSteersThenStopsTheRunningTurn() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-app-quick-steer-now-\(UUID().uuidString)", isDirectory: true)
        let pipeline = directory.appendingPathComponent("test.harn")
        let script = directory.appendingPathComponent("fake-harn.py")
        let log = directory.appendingPathComponent("stdin.jsonl")

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try "pipeline test() { }\n".write(to: pipeline, atomically: true, encoding: .utf8)
        try appReminderFakeHarnScript().write(to: script, atomically: true, encoding: .utf8)

        let vm = appReminderFakeHarnBridge(script: script, log: log)
        try await vm.start(pipelinePath: pipeline.path, task: "test", projectRoot: directory.path)
        defer { vm.cancel() }

        let manager = ConversationManager()
        manager.activeVMBridge = vm
        manager.sendQuickSteer(
            body: "Stop before the next tool dispatch.",
            mode: .interruptImmediate
        )

        let delivered = await eventually {
            manager.entries.first(where: { $0.kind == .userMessage })?.injectState == .delivered
        }
        XCTAssertTrue(delivered)
        let entry = try XCTUnwrap(manager.entries.first(where: { $0.kind == .userMessage }))
        XCTAssertEqual(entry.origin, .ideUser)
        XCTAssertTrue(manager.pendingSteeringReminders.isEmpty)

        let records = try appFakeHarnRecords(in: log)
        let steerIndex = try XCTUnwrap(records.firstIndex {
            $0["method"] as? String == "session/prompt" && ($0["params"] as? [String: Any])?["delivery"] != nil
        })
        let params = try XCTUnwrap(records[steerIndex]["params"] as? [String: Any])
        XCTAssertEqual(params["delivery"] as? String, "steer")
        XCTAssertEqual(params["messageId"] as? String, entry.id.uuidString)
        XCTAssertEqual((params["prompt"] as? [[String: Any]])?.first?["text"] as? String, "Stop before the next tool dispatch.")
        XCTAssertTrue(records[(steerIndex + 1)...].contains { $0["method"] as? String == "session/cancel" },
                      "deliver now is a steer followed by session/cancel")
        XCTAssertNil(try appJSONRPCRequest(in: log, method: "session/remind"))
    }

    func testIDEReminderDeliveryClearsPendingQuickSteer() throws {
        let manager = ConversationManager()
        manager.pendingReminderSteers = [PendingSteeringReminder(
            id: "ide-reminder-1",
            body: "Stop before dispatch.",
            mode: .finishStep,
            source: "bridge",
            dedupeKey: "ide/stop",
            ttlTurns: 1,
            createdAt: Date(),
            state: .pending,
            failureMessage: nil
        )]

        manager.markPendingReminderDelivered(ReminderEntry(
            reminderID: "ide-reminder-1",
            body: "Stop before dispatch.",
            dedupeKey: "ide/stop"
        ))

        XCTAssertTrue(manager.pendingSteeringReminders.isEmpty)
    }

    func testIDEPendingReminderRevokeWithoutCapabilityFallsBackToHide() throws {
        let manager = ConversationManager()
        manager.pendingReminderSteers = [PendingSteeringReminder(
            id: "ide-reminder-1",
            body: "Stop before dispatch.",
            mode: .finishStep,
            source: "bridge",
            dedupeKey: nil,
            ttlTurns: nil,
            createdAt: Date(),
            state: .pending,
            failureMessage: nil
        )]

        manager.revokePendingSteeringReminder(id: "ide-reminder-1")

        XCTAssertTrue(manager.pendingSteeringReminders.isEmpty)
    }

    func testIDEPendingReminderRevokeUsesActiveBridgeWhenAdvertised() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-app-reminder-revoke-\(UUID().uuidString)", isDirectory: true)
        let pipeline = directory.appendingPathComponent("test.harn")
        let script = directory.appendingPathComponent("fake-harn.py")
        let log = directory.appendingPathComponent("stdin.jsonl")

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try "pipeline test() { }\n".write(to: pipeline, atomically: true, encoding: .utf8)
        try appReminderFakeHarnScript().write(to: script, atomically: true, encoding: .utf8)

        let vm = appReminderFakeHarnBridge(script: script, log: log)
        try await vm.start(pipelinePath: pipeline.path, task: "test", projectRoot: directory.path)
        defer {
            vm.cancel()
        }

        let manager = ConversationManager()
        manager.activeVMBridge = vm
        manager.pendingReminderSteers = [PendingSteeringReminder(
            id: "rem-app",
            body: "Stop before dispatch.",
            mode: .finishStep,
            source: "bridge",
            dedupeKey: nil,
            ttlTurns: nil,
            createdAt: Date(),
            state: .pending,
            failureMessage: nil
        )]

        manager.revokePendingSteeringReminder(id: "rem-app")

        let removed = await eventually { manager.pendingSteeringReminders.isEmpty }
        XCTAssertTrue(removed)
        let request = try XCTUnwrap(appJSONRPCRequest(in: log, method: "session/revoke_reminder"))
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["sessionId"] as? String, "app-session")
        XCTAssertEqual(params["reminderId"] as? String, "rem-app")

        vm.cancel()
        _ = await vm.waitForExit()
    }

    func testIDERefreshesPendingRemindersFromActiveBridge() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-app-reminder-list-\(UUID().uuidString)", isDirectory: true)
        let pipeline = directory.appendingPathComponent("test.harn")
        let script = directory.appendingPathComponent("fake-harn.py")
        let log = directory.appendingPathComponent("stdin.jsonl")

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try "pipeline test() { }\n".write(to: pipeline, atomically: true, encoding: .utf8)
        try appReminderFakeHarnScript().write(to: script, atomically: true, encoding: .utf8)

        let vm = appReminderFakeHarnBridge(script: script, log: log)
        try await vm.start(pipelinePath: pipeline.path, task: "test", projectRoot: directory.path)
        defer {
            vm.cancel()
        }

        let manager = ConversationManager()
        manager.activeVMBridge = vm

        XCTAssertTrue(manager.hasSteeringControlSurface)
        XCTAssertEqual(manager.availableQuickSteerModes, [.finishStep, .interruptImmediate])

        manager.refreshPendingBridgeReminders()

        let refreshed = await eventually {
            manager.pendingSteeringReminders.first?.id == "rem-app"
        }
        XCTAssertTrue(refreshed)
        let reminder = try XCTUnwrap(manager.pendingSteeringReminders.first)
        XCTAssertEqual(reminder.body, "Wait for the current tool before editing.")
        XCTAssertEqual(reminder.mode, .finishStep)
        XCTAssertEqual(reminder.source, "bridge")
        XCTAssertEqual(reminder.dedupeKey, "ide/wait")
        XCTAssertEqual(reminder.ttlTurns, 2)

        let request = try XCTUnwrap(appJSONRPCRequest(in: log, method: "session/pending_prompts"))
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["sessionId"] as? String, "app-session")

        vm.cancel()
        _ = await vm.waitForExit()
    }

    func testIDEQuickSteerHidesUnadvertisedModesAndRejectsUnsupportedAuditNote() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-app-quick-steer-capability-\(UUID().uuidString)", isDirectory: true)
        let pipeline = directory.appendingPathComponent("test.harn")
        let script = directory.appendingPathComponent("fake-harn.py")
        let log = directory.appendingPathComponent("stdin.jsonl")

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try "pipeline test() { }\n".write(to: pipeline, atomically: true, encoding: .utf8)
        try appReminderFakeHarnScript().write(to: script, atomically: true, encoding: .utf8)

        let vm = appReminderFakeHarnBridge(
            script: script,
            log: log,
            supportsSteer: false,
            reminderModes: []
        )
        try await vm.start(pipelinePath: pipeline.path, task: "test", projectRoot: directory.path)
        defer { vm.cancel() }

        let manager = ConversationManager()
        manager.activeVMBridge = vm
        XCTAssertEqual(manager.availableQuickSteerModes, [])

        manager.sendQuickSteer(body: "Keep this note", mode: .auditOnly)

        XCTAssertEqual(
            manager.entries.last?.text,
            L10n.Steering.auditNoteUnsupported
        )
        XCTAssertFalse(try appFakeHarnRecords(in: log).contains { $0["method"] as? String == "session/remind" })

        vm.cancel()
        _ = await vm.waitForExit()
        XCTAssertEqual(vm.recordUserAuditNote("After the session ended"), .unavailable)
    }

    func testIDECancelInFlightToolCallWithoutBridgeAppendsUnavailableNotice() throws {
        let manager = ConversationManager()

        manager.cancelToolCall(toolCallId: "tool-active-123456")

        let notice = try XCTUnwrap(manager.entries.last)
        XCTAssertEqual(notice.kind, .assistantText)
        XCTAssertEqual(notice.origin, .system)
        XCTAssertEqual(notice.stream, .activity)
        XCTAssertTrue(notice.text.contains("could not be sent"))
        XCTAssertTrue(notice.text.contains("tool-active-"))
    }

    func testIDEConsumesFeedbackInjectedAgentEventAsBanner() throws {
        let scenario = try CrossSurfaceAcceptanceSpec
            .load(anchorFilePath: #filePath)
            .scenario(id: "mid_turn_steering")
        let agentEvent = try XCTUnwrap(scenario.agentEvent)
        let needle = try XCTUnwrap(scenario.expected.string("agent_event_message_contains"))
        let kind = try XCTUnwrap(scenario.expected.string("agent_event_kind"))

        let event = try XCTUnwrap(HarnAgentEventParams(.object(agentEvent)))
        XCTAssertEqual(event.kind.rawValue, kind)
        let banner = try XCTUnwrap(event.bannerMessage)

        XCTAssertEqual(event.kind, .feedbackInjected)
        XCTAssertTrue(banner.contains(needle), "banner '\(banner)' must surface steering content for the UI")

        // Driven through the real delegate rather than a hand-built entry.
        // The old version appended `"Warning: \(banner)"` itself, so it kept
        // passing while the arm it stood for changed underneath it twice
        // (#6683 removed the prefix, #6684 removed the token).
        let tree = ConversationTree()
        let delegate = IDEAgentDelegate(tree: tree)
        XCTAssertFalse(
            delegate.agentDidReceiveHarnAgentEvent(event),
            "user_steering is not a kind the IDE classifies, so it takes the prose arm"
        )
        delegate.agentDidReceiveWarning(banner)

        let rendered = try XCTUnwrap(drainMainQueue { tree.activePath().last?.entry })
        XCTAssertEqual(rendered.stream, .activity)
        XCTAssertEqual(rendered.origin, .system)
        XCTAssertTrue(rendered.text.contains(needle))
        XCTAssertFalse(
            rendered.text.contains(try XCTUnwrap(agentEvent.string("feedbackKind"))),
            "the reader's row carries a wire token: \(rendered.text)"
        )
    }

    /// A kind the IDE does classify takes the typed path instead, and reaches
    /// the reader as a typed advisory whose body is the runtime's guidance
    /// with no label to strip. This is the other half of the contract: the
    /// classification comes off `feedbackKind`, never off the rendered prose.
    func testIDEClassifiesFeedbackFromTheTypedFieldNotTheBanner() throws {
        let event = try XCTUnwrap(HarnAgentEventParams(.object([
            "kind": .string("feedback_injected"),
            "sessionId": .string("acceptance-session"),
            "feedbackKind": .string("pace_check"),
            "content": .string("You are over halfway through the budget.")
        ])))

        XCTAssertEqual(
            RuntimeFeedbackAdvisoryKind.classify(event: event),
            .paceCheck,
            "classification must read the typed field"
        )

        let tree = ConversationTree()
        let delegate = IDEAgentDelegate(tree: tree)
        XCTAssertTrue(delegate.agentDidReceiveHarnAgentEvent(event))

        let rendered = try XCTUnwrap(drainMainQueue { tree.activePath().last?.entry })
        XCTAssertEqual(rendered.advisoryKind, .paceCheck)
        XCTAssertEqual(rendered.text, "You are over halfway through the budget.")
        XCTAssertFalse(rendered.text.contains("pace_check"))
    }

    /// The delegate appends from `DispatchQueue.main.async`, so a test has to
    /// let the main queue turn before reading the tree.
    private func drainMainQueue<T>(_ read: @escaping () -> T) -> T {
        let settled = expectation(description: "main queue drained")
        var value: T?
        DispatchQueue.main.async {
            value = read()
            settled.fulfill()
        }
        wait(for: [settled], timeout: 2)
        return value!
    }
}

private func appReminderFakeHarnScript() -> String {
    """
    import json
    import os
    import sys

    log_path = os.environ["BURIN_APP_FAKE_HARN_LOG"]
    with open(log_path, "a", encoding="utf-8") as log:
        for line in sys.stdin:
            log.write(line)
            log.flush()
            message = json.loads(line)
            if "id" not in message:
                continue
            method = message.get("method")
            if method == "initialize":
                delivery = {"queue": {}}
                if os.environ.get("BURIN_APP_FAKE_HARN_STEER", "true") == "true":
                    delivery["steer"] = {}
                result = {
                    "agentCapabilities": {
                        "promptCapabilities": {"delivery": delivery},
                        "session": {
                            "remind": {
                                "modes": [mode for mode in os.environ.get("BURIN_APP_FAKE_HARN_REMINDER_MODES", "finish_step").split(",") if mode],
                                "pending": {"list": True, "revoke": True},
                            },
                        },
                    },
                }
            elif method == "session/new":
                result = {"sessionId": "app-session"}
            elif method == "session/prompt" and message["params"].get("delivery"):
                result = {"messageId": message["params"].get("messageId")}
            elif method == "session/prompt":
                result = {
                    "stopReason": "end_turn",
                    "_meta": {
                        "harn": {
                            "terminal": {
                                "kind": "natural",
                                "reason": "completed",
                                "owner": "agent",
                            },
                        },
                    },
                }
            elif method == "session/revoke_reminder":
                result = {
                    "reminderId": message.get("params", {}).get("reminderId"),
                    "status": "revoked",
                }
            elif method == "session/pending_prompts":
                result = {
                    "prompts": [],
                    "reminders": [{
                        "kind": "reminder",
                        "reminderId": "rem-app",
                        "body": "Wait for the current tool before editing.",
                        "mode": "finish_step",
                        "source": "bridge",
                        "dedupeKey": "ide/wait",
                        "ttlTurns": 2,
                        "position": 0,
                    }],
                }
            else:
                result = {}
            response = {"jsonrpc": "2.0", "id": message["id"], "result": result}
            print(json.dumps(response), flush=True)
    """
}

private func appReminderFakeHarnBridge(
    script: URL,
    log: URL,
    supportsSteer: Bool = true,
    reminderModes: [String] = ["finish_step"]
) -> HarnVMBridge {
    HarnAgentTurn(
        binaryPath: "/usr/bin/python3",
        config: HarnVMConfig(
            timeoutSeconds: 30,
            launchArgumentsPrefix: [script.path],
            extraEnvironment: [
                "BURIN_APP_FAKE_HARN_LOG": log.path,
                "BURIN_APP_FAKE_HARN_STEER": supportsSteer ? "true" : "false",
                "BURIN_APP_FAKE_HARN_REMINDER_MODES": reminderModes.joined(separator: ",")
            ]
        )
    ).bridge
}

@MainActor
private func eventually(
    timeout: TimeInterval = 2,
    _ condition: @escaping () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() {
            return true
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
    return condition()
}

/// Every message the app sent the fake Harn, requests and notifications, in order.
private func appFakeHarnRecords(in log: URL) throws -> [[String: Any]] {
    let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
    return try text.split(separator: "\n").compactMap {
        try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
    }
}

private func appJSONRPCRequest(in log: URL, method: String) throws -> [String: Any]? {
    guard let data = try? Data(contentsOf: log),
          let text = String(data: data, encoding: .utf8) else {
        return nil
    }
    for line in text.split(separator: "\n") {
        let data = Data(line.utf8)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["method"] as? String == method,
              object["id"] != nil else { continue }
        return object
    }
    return nil
}

private func jsonObject(_ value: ACPValue) -> Any {
    switch value {
    case .null:
        return NSNull()
    case .bool(let bool):
        return bool
    case .int(let int):
        return int
    case .double(let double):
        return double
    case .string(let string):
        return string
    case .array(let values):
        return values.map(jsonObject)
    case .object(let values):
        return values.mapValues(jsonObject)
    }
}

private extension Dictionary where Key == String, Value == ACPValue {
    func string(_ key: String) -> String? {
        self[key]?.stringValue
    }

    func stringArray(_ key: String) -> [String] {
        self[key]?.arrayValue?.compactMap(\.stringValue) ?? []
    }
}
