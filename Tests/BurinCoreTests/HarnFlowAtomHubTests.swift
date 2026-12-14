import XCTest
import CollaborationEngine
@testable import BurinCore

final class HarnFlowAtomHubTests: XCTestCase {
    func testBuffersAtomsUntilMatchingBridgeRegisters() throws {
        let hub = HarnFlowAtomHub()
        let event = try makeEvent(path: "/tmp/project/file.swift", content: "a")
        hub.emit(event)

        XCTAssertEqual(hub.bufferedCount(), 1)

        let received = LockedCapture<FlowAtomEvent>()
        _ = hub.register(projectRoot: "/tmp/project") { event in
            received.append(event)
        }

        XCTAssertEqual(received.values, [event])
        XCTAssertEqual(hub.bufferedCount(), 0)
    }

    func testPreservesCausalOrderForSlowBridgeQueue() throws {
        let hub = HarnFlowAtomHub()
        let received = LockedCapture<String>()
        _ = hub.register(projectRoot: "/tmp/project") { event in
            received.append(event.atom.ops.first?.content ?? "")
        }

        hub.emit(try makeEvent(path: "/tmp/project/file.swift", content: "a"))
        hub.emit(try makeEvent(path: "/tmp/project/file.swift", content: "b"))
        hub.emit(try makeEvent(path: "/tmp/project/file.swift", content: "c"))

        XCTAssertEqual(received.values, ["a", "b", "c"])
        XCTAssertEqual(hub.bufferedCount(), 0)
    }

    func testRelativePathsAreDeliveredToActiveBridge() throws {
        let hub = HarnFlowAtomHub()
        let received = LockedCapture<FlowAtomEvent>()
        _ = hub.register(projectRoot: "/tmp/project") { event in
            received.append(event)
        }

        let event = try makeEvent(path: "file.swift", content: "a")
        hub.emit(event)

        XCTAssertEqual(received.values, [event])
    }

    private func makeEvent(path: String, content: String) throws -> FlowAtomEvent {
        let provenance = FlowProvenance(
            principal: "site-a",
            persona: "user",
            agentRunId: "run-1",
            traceId: "trace-1",
            transcriptRef: "transcript-1",
            timestamp: "2026-04-25T12:00:00Z"
        )
        let atom = try FlowAtom(
            ops: [FlowTextOp(kind: .insert, offset: 0, content: content)],
            provenance: provenance
        )
        return FlowAtomEvent(path: path, siteId: "site-a", atom: atom)
    }
}

private final class LockedCapture<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Value] = []

    var values: [Value] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ value: Value) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }
}
