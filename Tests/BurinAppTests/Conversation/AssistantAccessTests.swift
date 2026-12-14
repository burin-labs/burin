import Foundation
import SwiftUI
import ViewInspector
import XCTest
@testable import BurinCore
@testable import BurinApp

@MainActor
final class AssistantAccessTests: XCTestCase {
    func testAnOlderRuntimeCallbackCannotBorrowANewerTurnsApproval() async throws {
        let manager = ConversationManager()
        manager.chatMode = .ask
        manager.acceptAssistantTurn(task: "Explain the code")
        manager.isProcessing = true
        let callbacks = HostCallbackRegistry()
        manager.registerHostCallbacks(callbacks, env: IDEAgentEnvironment(from: manager))

        manager.executionGeneration = UUID()
        manager.chatMode = .agent
        manager.pendingPlanApproval = true
        manager.acceptAssistantTurn(task: "Execute a different approved plan")
        let current = manager.runtimePipelineInputPayload(model: ModelRegistry.shared.selectedModel)
        XCTAssertEqual(current["turn_authority"], .string("write"))
        let inputCallback = try XCTUnwrap(callbacks.get("host.runtime.pipeline_input"))
        let older = try await inputCallback([:])
        let payload = try XCTUnwrap(older.asDict)
        XCTAssertEqual(payload["turn_authority"], .string("read_only"))
        XCTAssertEqual(payload["approved_plan"], .bool(false))
        XCTAssertEqual(payload["task"], .string("Explain the code"))
        let modeCallback = try XCTUnwrap(callbacks.get("get_chat_mode"))
        let olderMode = try await modeCallback([:])
        XCTAssertEqual(olderMode, .string("ask"))
    }

    func testFullWindowPlanCanBeApprovedAfterThePlanningTurnEnds() throws {
        let manager = ConversationManager()
        let entry = ChatEntry(kind: .plannerPlan, text: #"{"direction":"Update the parser","tasks":["Change the parser"],"ready":true}"#)
        manager.tree.append(entry: entry, parentId: nil)
        let view = AgentModeView(conversation: manager, fileSystem: FileSystemModel(),
                                 harnSidebarStore: HarnOrchestratorSidebarStore())
        manager.isProcessing = true
        let pending = try view.agentMessageView(entry).inspect().find(button: "Approve & execute")
        XCTAssertTrue(pending.isDisabled())
        manager.isProcessing = false
        let approve = try view.agentMessageView(entry).inspect().find(button: "Approve & execute")
        XCTAssertFalse(approve.isDisabled())
        try approve.tap()
        XCTAssertEqual(manager.tree.nodes[entry.id]?.entry.toolResult, "approved")
    }

    func testAccessControlNamesItsLimitAndLocksDuringAPlanTurn() throws {
        let manager = ConversationManager()
        manager.setAssistantAccess(.plan)
        let picker = AssistantAccessPicker(conversation: manager)
        let menu = try picker.inspect().find(ViewType.Menu.self)
        XCTAssertFalse(try menu.accessibilityLabel().string().isEmpty)
        let accessValue = try menu.accessibilityValue().string()
        XCTAssertFalse(accessValue.isEmpty)
        XCTAssertFalse(menu.isDisabled())

        manager.acceptAssistantTurn(task: "Plan the change")
        manager.isProcessing = true
        let locked = try picker.inspect().find(ViewType.Menu.self)
        XCTAssertTrue(locked.isDisabled())
        XCTAssertEqual(try locked.accessibilityValue().string(), accessValue)
    }

    func testBothNativeComposersPresentTheSameAccessControl() throws {
        let manager = ConversationManager()
        let fileSystem = FileSystemModel()
        let agent = AgentModeView(
            conversation: manager, fileSystem: fileSystem,
            harnSidebarStore: HarnOrchestratorSidebarStore()
        )
        XCTAssertNoThrow(try agent.inspect().find(viewWithAccessibilityIdentifier: "assistant-turn-access"))
        let panel = LLMPanelView(conversation: manager, harnSidebarStore: HarnOrchestratorSidebarStore())
        XCTAssertNoThrow(try panel.inspect().find(viewWithAccessibilityIdentifier: "assistant-turn-access"))
    }

    func testEveryExistingModeProjectsToAnAccessLimit() {
        let expected: [(ChatMode, AssistantAccess)] = [
            (.agent, .automatic), (.ask, .readOnly), (.research, .readOnly),
            (.plan, .plan), (.architect, .plan)
        ]
        XCTAssertEqual(expected.count, ChatMode.allCases.count)
        for (mode, access) in expected {
            let manager = ConversationManager()
            manager.chatMode = mode
            XCTAssertEqual(manager.assistantAccess, access)
            let payload = manager.runtimePipelineInputPayload(model: ModelRegistry.shared.selectedModel)
            XCTAssertEqual(payload["selected_mode"], .string(mode.rawValue.lowercased()))
            XCTAssertEqual(payload["turn_authority"], .string(access.rawValue))
            XCTAssertEqual(payload["approved_plan"], .bool(false))
        }
    }

    func testAcceptedLimitAndTaskSurviveSteeringAndModeChanges() {
        let manager = ConversationManager()
        manager.setAssistantAccess(.readOnly)
        manager.acceptAssistantTurn(task: "Explain this file")
        manager.isProcessing = true
        manager.runtimeState.activeExecutionState = .local
        manager.entries = [ChatEntry(kind: .userMessage, text: "Now edit it")]
        manager.setAssistantAccess(.automatic)
        XCTAssertEqual(manager.chatMode, .ask)

        // Internal callers also cannot widen the accepted runtime input.
        manager.chatMode = .agent
        let payload = manager.runtimePipelineInputPayload(model: ModelRegistry.shared.selectedModel)
        XCTAssertEqual(payload["selected_mode"], .string("ask"))
        XCTAssertEqual(payload["chat_mode"], .string("ask"))
        XCTAssertEqual(payload["turn_authority"], .string("read_only"))
        XCTAssertEqual(payload["task"], .string("Explain this file"))
        XCTAssertEqual(manager.assistantAccess, .readOnly)
        XCTAssertFalse(manager.canChangeAssistantAccess)

        manager.isProcessing = false
        manager.setAssistantAccess(.plan)
        XCTAssertEqual(manager.assistantAccess, .plan)
        XCTAssertEqual(manager.runtimePipelineInputPayload(model: ModelRegistry.shared.selectedModel)["turn_authority"], .string("plan"))
    }

    func testAdmissionLocksAccessBeforeTheRunStarts() {
        let manager = ConversationManager()
        manager.chatMode = .plan
        manager.admittingTurn = true
        manager.acceptAssistantTurn(task: "Plan the change")
        manager.setAssistantAccess(.automatic)
        XCTAssertEqual(manager.chatMode, .plan)
        XCTAssertFalse(manager.canChangeAssistantAccess)
    }

    func testApprovalIsConsumedByOnlyOneTurn() {
        let manager = ConversationManager()
        manager.pendingPlanApproval = true
        manager.acceptAssistantTurn(task: "Execute the approved plan")
        manager.isProcessing = true
        let approved = manager.runtimePipelineInputPayload(model: ModelRegistry.shared.selectedModel)
        XCTAssertEqual(approved["turn_authority"], .string("write"))
        XCTAssertEqual(approved["approved_plan"], .bool(true))
        XCTAssertFalse(manager.pendingPlanApproval)

        manager.isProcessing = false
        manager.acceptAssistantTurn(task: "Another task")
        manager.isProcessing = true
        let next = manager.runtimePipelineInputPayload(model: ModelRegistry.shared.selectedModel)
        XCTAssertEqual(next["turn_authority"], .string("automatic"))
        XCTAssertEqual(next["approved_plan"], .bool(false))
    }
}
