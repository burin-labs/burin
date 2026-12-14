import Foundation
import XCTest
@testable import BurinCore

final class HarnHostServerStartupProgressTests: XCTestCase {
    func testNativeStartupProgressUsesTheCanonicalNarrationProjection() throws {
        let (native, nativeRecorder) = try makeServer()
        let (canonical, canonicalRecorder) = try makeServer()
        let messages = ["Preparing your project", "Reading project instructions", "Ready to start"]

        for message in messages {
            native.handleNotification(method: HarnProtocolConstants.harnAgentEventMethod, params: nativeEvent(message: message))
            canonical.handleNotification(method: "session/update", params: .object([
                "sessionUpdate": .string("progress"),
                "_meta": .object(["harn": .object([
                    "phase": .string("narration"),
                    "message": .string(message)
                ])])
            ]))
        }

        XCTAssertEqual(canonicalRecorder.descriptions, messages, "the canonical route must actually publish progress")
        let rows = try JSONSerialization.data(withJSONObject: [
            "native": nativeRecorder.descriptions,
            "canonical": canonicalRecorder.descriptions
        ], options: [.sortedKeys])
        FileHandle.standardOutput.write(Data("STARTUP_PROGRESS_ROWS ".utf8) + rows + Data("\n".utf8))
        XCTAssertEqual(nativeRecorder.descriptions, canonicalRecorder.descriptions)

        native.handleNotification(method: HarnProtocolConstants.harnAgentEventMethod, params: nativeEvent(message: nil))
        native.handleNotification(method: HarnProtocolConstants.harnAgentEventMethod, params: nativeEvent(
            message: "Plan entries take precedence over narration",
            entries: [.object(["content": .string("Check the project"), "status": .string("pending")])]
        ))
        XCTAssertEqual(nativeRecorder.descriptions, messages, "non-narration events must not create narration rows")
    }

    private func nativeEvent(message: String?, entries: [ACPValue] = []) -> ACPValue {
        .object([
            "sessionId": .string("startup-session"),
            "kind": .string(HarnAgentEventParams.Kind.progressReported.rawValue),
            "message": message.map(ACPValue.string) ?? .null,
            "entries": .array(entries),
            "replace": .bool(false),
            "metadata": .object([
                "phase": .string("module_preparation"),
                "data": .object(["state": .string("completed")])
            ])
        ])
    }

    private func makeServer() throws -> (HarnHostServer, StartupProgressRecorder) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("startup-progress-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let recorder = StartupProgressRecorder()
        let server = HarnHostServer(
            context: AgentContext(projectRoot: root.path, task: "startup"),
            environment: MinimalAgentEnvironment(projectRoot: root.path),
            delegate: recorder,
            pipelineBridge: HarnPipelineBridge(agentDelegate: recorder)
        )
        return (server, recorder)
    }
}

private final class StartupProgressRecorder: AgentDelegate {
    private let state = MutexBox(initialState: [String]())
    var descriptions: [String] { state.withLock { $0 } }

    func agentDidUpdateProgress(_ progress: AgentProgress) {
        state.withLock { $0.append(progress.description) }
    }
}
