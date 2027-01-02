@testable import BurinCore
import XCTest

final class HarnSessionRegistryTests: XCTestCase {

    #if canImport(Combine)
    private func withRegistry(_ body: @MainActor (HarnSessionRegistry) -> Void) async {
        await MainActor.run {
            body(HarnSessionRegistry())
        }
    }
    #else
    private func withRegistry(_ body: (HarnSessionRegistry) -> Void) async {
        body(HarnSessionRegistry())
    }
    #endif

    func testFailureKeepsItsReasonUntilTheSessionRunsAgain() async {
        await withRegistry { registry in
            let entry = HarnSessionEntry(kind: .agentLoop, label: "probe", projectRoot: "/tmp", state: .running)
            registry.register(entry)

            registry.updateState(id: entry.id, state: .failed, failureReason: "The model provider refused the key.")
            XCTAssertEqual(registry.entries.first?.failureReason, "The model provider refused the key.")
            XCTAssertEqual(registry.entries.first?.failureAcknowledged, false)

            registry.acknowledgeFailure(id: entry.id)
            XCTAssertEqual(registry.entries.first?.failureAcknowledged, true)

            registry.updateState(id: entry.id, state: .running)
            XCTAssertNil(registry.entries.first?.failureReason)
            XCTAssertEqual(registry.entries.first?.failureAcknowledged, false)
            // Only a failure can be acknowledged.
            registry.acknowledgeFailure(id: entry.id)
            XCTAssertEqual(registry.entries.first?.failureAcknowledged, false)
        }
    }

    func testDismissingAFailureWritesThroughToTheRestartSnapshot() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("session-dismiss-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = PersistentSessionRegistry(storeURL: dir.appendingPathComponent("registry.json"))
        let entry = HarnSessionEntry(kind: .agentLoop, label: "probe", projectRoot: "/tmp", state: .running)
        await withRegistry { registry in
            registry.persistentCache = cache
            registry.register(entry)
            registry.updateState(id: entry.id, state: .failed, failureReason: "The model provider refused the key.")
            registry.acknowledgeFailure(id: entry.id)
        }

        cache.flush()
        let record = try XCTUnwrap(cache.load().records.first { $0.id == entry.id.uuidString })
        let restored = try XCTUnwrap(HarnSessionEntry.from(persistent: record))
        XCTAssertEqual(restored.failureReason, "The model provider refused the key.")
        XCTAssertTrue(restored.failureAcknowledged)
    }

    func testTitleIsTheRequestsFirstLineCutAtAWord() {
        XCTAssertEqual(HarnSessionEntry.title(forTask: "  \n Fix the   login bug\nmore detail", fallback: "Chat"), "Fix the login bug")
        XCTAssertEqual(HarnSessionEntry.title(forTask: " \n ", fallback: "Chat"), "Chat")
        let long = "Use your shell command tool to run exactly these two commands, one at a time, and report each exit code"
        let title = HarnSessionEntry.title(forTask: long, fallback: "Chat")
        XCTAssertEqual(title, "Use your shell command tool to run exactly these two commands, one at a time…")
        XCTAssertLessThanOrEqual(title.count, 81)
    }

    func testRegisterAndRemove() async {
        await withRegistry { registry in
            let entry = HarnSessionEntry(
                kind: .debugLaunch,
                label: "auto.harn",
                projectRoot: "/tmp/project"
            )
            registry.register(entry)
            XCTAssertEqual(registry.entries.count, 1)
            XCTAssertEqual(registry.entries.first?.label, "auto.harn")

            registry.remove(id: entry.id)
            XCTAssertEqual(registry.entries.count, 0)
        }
    }

    func testStateTransitions() async {
        await withRegistry { registry in
            let entry = HarnSessionEntry(
                kind: .agentLoop,
                label: "agent loop",
                projectRoot: "/tmp"
            )
            registry.register(entry)
            XCTAssertEqual(registry.liveCount, 1)

            registry.updateState(id: entry.id, state: .running)
            registry.updateState(id: entry.id, state: .paused)
            XCTAssertEqual(registry.entry(id: entry.id)?.state, .paused)
            XCTAssertEqual(registry.liveCount, 1)

            registry.updateState(id: entry.id, state: .finished)
            XCTAssertNotNil(registry.entry(id: entry.id)?.endedAt)
            XCTAssertEqual(registry.liveCount, 0)
        }
    }

    func testChatsCutOffWhenBurinEndedComeBackAsStopped() async {
        await withRegistry { registry in
            let states: [HarnSessionState] = [.starting, .running, .paused, .finished, .failed]
            let entries = states.map { HarnSessionEntry(kind: .agentLoop, label: $0.rawValue, projectRoot: "/p", state: $0) }
            let lastSaved = Date(timeIntervalSince1970: 1_700_000_100)
            registry.rehydrate(from: .init(updatedAt: lastSaved, records: entries.map { $0.toPersistentRecord() }))
            XCTAssertEqual(registry.entries.map(\.state), [.stopped, .stopped, .stopped, .finished, .failed])
            XCTAssertEqual(registry.entries.map(\.endedAt), [lastSaved, lastSaved, lastSaved, nil, nil])

            // Work of this launch is not touched.
            registry.updateState(id: entries[0].id, state: .running)
            registry.rehydrate(from: .init(updatedAt: lastSaved, records: [entries[0].toPersistentRecord()]))
            XCTAssertEqual(registry.entries.count, 5)
            XCTAssertEqual(registry.entry(id: entries[0].id)?.state, .running)
        }
    }

    func testConcurrentSessions() async {
        await withRegistry { registry in
            let a = HarnSessionEntry(kind: .agentLoop, label: "a", projectRoot: "/p")
            let b = HarnSessionEntry(kind: .debugLaunch, label: "b", projectRoot: "/p")
            let c = HarnSessionEntry(kind: .notebookCell, label: "c", projectRoot: "/p")
            registry.register(a)
            registry.register(b)
            registry.register(c)

            XCTAssertEqual(registry.entries.count, 3)
            // Most-recent-first ordering.
            XCTAssertEqual(registry.entries.map(\.label), ["c", "b", "a"])

            registry.updateState(id: a.id, state: .running)
            registry.updateState(id: b.id, state: .finished)
            XCTAssertEqual(registry.liveCount, 2)  // a running + c starting
        }
    }

    func testTranscriptAppend() async {
        await withRegistry { registry in
            let entry = HarnSessionEntry(kind: .agentLoop, label: "t", projectRoot: "/p")
            registry.register(entry)
            registry.appendTranscript(id: entry.id, message: ["role": "user", "content": "hi"])
            registry.appendTranscript(id: entry.id, message: ["role": "assistant", "content": "hello"])
            XCTAssertEqual(registry.entry(id: entry.id)?.transcriptSnapshot.count, 2)
        }
    }

    func testRegisterChildLinksParent() async {
        await withRegistry { registry in
            let parent = HarnSessionEntry(kind: .agentLoop, label: "parent", projectRoot: "/p")
            let child = HarnSessionEntry(
                kind: .agentLoop,
                label: "child",
                projectRoot: "/p",
                parentId: parent.id.uuidString,
                branchedAtEventIndex: 3
            )

            registry.register(parent)
            registry.register(child)

            XCTAssertEqual(registry.entry(id: child.id)?.parentId, parent.id.uuidString)
            XCTAssertEqual(registry.entry(id: child.id)?.branchedAtEventIndex, 3)
            XCTAssertEqual(registry.entry(id: parent.id)?.childIds, [child.id.uuidString])
        }
    }

    func testRunRecordAttach() async {
        await withRegistry { registry in
            let entry = HarnSessionEntry(kind: .debugLaunch, label: "r", projectRoot: "/p")
            registry.register(entry)
            registry.attachRunRecord(id: entry.id, path: "/tmp/run.json")
            XCTAssertEqual(registry.entry(id: entry.id)?.runRecordPath, "/tmp/run.json")
        }
    }

    /// On quit. A chat still at work, in whichever window, did not finish. One
    /// that had already ended keeps its state and its time.
    func testTerminateAllStopsOnlyChatsStillAtWork() async {
        await withRegistry { registry in
            let states: [HarnSessionState] = [.starting, .running, .paused, .finished, .stopped, .failed]
            let entries = states.map { state in
                let entry = HarnSessionEntry(kind: .agentLoop, label: "\(state)", projectRoot: "/\(state)")
                registry.register(entry)
                registry.updateState(id: entry.id, state: state, failureReason: state == .failed ? "no" : nil)
                return entry.id
            }
            let before = entries.map { registry.entry(id: $0)?.endedAt }
            registry.terminateAll()
            XCTAssertEqual(
                entries.map { registry.entry(id: $0)?.state },
                [.stopped, .stopped, .stopped, .finished, .stopped, .failed]
            )
            XCTAssertEqual(entries[3...].map { registry.entry(id: $0)?.endedAt }, Array(before[3...]))
            XCTAssertEqual(registry.entry(id: entries[5])?.failureReason, "no")
            XCTAssertEqual(registry.liveCount, 0)
        }
    }
}
