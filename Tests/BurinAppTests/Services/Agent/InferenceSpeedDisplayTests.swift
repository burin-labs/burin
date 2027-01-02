import Foundation
import BurinCore
import Dispatch
import ViewInspector
import XCTest
@testable import BurinApp
import AcceptanceSupport

@MainActor
final class InferenceSpeedDisplayTests: XCTestCase {
    private struct Stage {
        let final: Bool
        let source: String
        let rate: Double?
        let label: String?
    }

    private let stages = [
        Stage(final: false, source: "estimated", rate: 68.6, label: "~69 tok/s"),
        Stage(final: true, source: "estimated", rate: nil, label: nil),
        Stage(final: false, source: "estimated", rate: 68.6, label: "~69 tok/s"),
        Stage(final: true, source: "provider", rate: 51.0, label: "~51 tok/s"),
        Stage(final: true, source: "server", rate: 51.0, label: "51 tok/s")
    ]

    private func assertForcedRestoreClearsSpeed(_ manager: ConversationManager) {
        let history = manager.chatHistory
        let savedID = history.createConversation(title: "Inference speed restore test")
        defer { history.deleteConversation(id: savedID) }
        let panel = LLMPanelView(conversation: manager, harnSidebarStore: HarnOrchestratorSidebarStore())
        panel.restoreActiveConversationIfNeeded(force: true)
        XCTAssertEqual(history.activeConversationId, savedID, "the selected saved conversation was restored")
        XCTAssertNil(manager.runtimeState.inferenceSpeed, "a forced restore cannot show another session's speed")
    }

    func testNativeNotificationReachesChipAndSharedVisibilitySetting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "InferenceSpeed-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestUserDefaults.suite(suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let manager = ConversationManager(defaults: defaults)
        manager.isProcessing = true
        let delegate = IDEAgentDelegate(tree: manager.tree, manager: manager)
        let host = HarnHostServer(
            context: AgentContext(projectRoot: root.path, task: "test"),
            environment: MinimalAgentEnvironment(projectRoot: root.path),
            delegate: delegate,
            pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        )
        let detail = StatusLineDetailStore(configPath: root.appendingPathComponent("config.json").path)
        detail.set(.standard)

        func send(_ stage: Stage) {
            host.handleNotification(method: "session/update", params: .object([
                "sessionId": .string("speed-session"),
                "update": .object([
                    "sessionUpdate": .string("inference_speed"),
                    "_meta": .object(["harn": .object([
                        "kind": .string("inference_speed"),
                        "callId": .string("speed-call"),
                        "provider": .string("fixture-provider"),
                        "model": .string("fixture-model"),
                        "phase": .string(stage.final ? "complete" : "responding"),
                        "isFinal": .bool(stage.final),
                        "elapsedMs": .int(6_300),
                        "timeToFirstTokenMs": .int(1_300),
                        "outputTokens": .int(255),
                        "outputTokensPerSecond": stage.rate.map(ACPValue.double) ?? .null,
                        "tokenSource": .string(stage.source)
                    ])])
                ])
            ]))
        }

        let old = Date(timeIntervalSince1970: 0)
        manager.agentProgress = AgentProgress(currentStep: 2, description: HarnHostServer.turnRunningDescription,
                                              startTime: old, lastActivityAt: old)
        for stage in stages {
            manager.agentProgress?.lastActivityAt = old
            send(stage)
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            let sample = try XCTUnwrap(manager.runtimeState.inferenceSpeed)
            XCTAssertEqual(sample.callId, "speed-call")
            let progress = try XCTUnwrap(manager.agentProgress)
            XCTAssertEqual(progress.currentStep, 2)
            XCTAssertEqual(progress.startTime, old)
            if !stage.final {
                XCTAssertGreaterThan(progress.lastActivityAt, old)
                XCTAssertEqual(progress.description, "Writing an answer...")
                send(stage)
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
                XCTAssertEqual(manager.agentProgress?.lastActivityAt, progress.lastActivityAt)
            }
            let chip = InferenceSpeedChip(speed: sample, detail: detail)
            guard let expected = stage.label else {
                XCTAssertThrowsError(try chip.inspect().find(ViewType.Text.self))
                continue
            }
            XCTAssertNoThrow(try chip.inspect().find(text: expected))
            if !stage.final {
                manager.isProcessing = false
                XCTAssertNil(manager.runtimeState.inferenceSpeed, "a cancelled stream cannot retain a live chip")
                manager.isProcessing = true
            }
            detail.set(.simplified)
            XCTAssertThrowsError(try chip.inspect().find(text: expected))
            detail.set(.standard)
        }

        XCTAssertThrowsError(try InferenceSpeedChip(speed: nil, detail: detail).inspect().find(ViewType.Text.self))
        manager.representedSessionID = "speed-session"
        XCTAssertNotNil(manager.runtimeState.inferenceSpeed, "the turn's final identity publication keeps its measurement")
        manager.isProcessing = false
        XCTAssertNotNil(manager.runtimeState.inferenceSpeed, "a settled measurement survives the turn")
        manager.restoreCanonicalTranscript([], sessionID: "speed-session")
        XCTAssertNotNil(manager.runtimeState.inferenceSpeed, "restoring the same session keeps its measurement")
        assertForcedRestoreClearsSpeed(manager)

        manager.restoreCanonicalTranscript([], sessionID: "another-session")
        XCTAssertNil(manager.runtimeState.inferenceSpeed)

        manager.isProcessing = true
        send(Stage(final: false, source: "estimated", rate: 68.6, label: "~69 tok/s"))
        manager.isProcessing = false
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertNil(manager.runtimeState.inferenceSpeed, "a queued live update cannot revive a finished turn")
    }
}
