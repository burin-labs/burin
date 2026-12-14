//
//  SubagentReconnectIntegrationTests.swift
//  BurinAppTests
//
//  End-to-end coverage for the reconnect-loop subagent re-sync flow
//  (#945). Exercises the full path the IDE walks at restore time:
//    1. SubagentCheckpointBuilder captures the parent's child handles
//       from a runtime PipelineTrace + TranscriptStore.
//    2. The handles round-trip through SavedConversation's JSON shape
//       (same encoder/decoder configuration as ChatHistoryService).
//    3. ConversationManager.restoreCheckpointedSubagents reconciles the
//       decoded handles against a fresh runtime trace and writes the
//       three outcomes — restored, stale, discovered — back into the
//       transcript with the right state, reason, and status fields.
//

@testable import BurinApp
@testable import BurinCore
import XCTest
import AcceptanceSupport

@MainActor
final class SubagentReconnectIntegrationTests: XCTestCase {

    /// The "kill IDE, restart, reconnect" path. A parent session at
    /// checkpoint time owns three suspended children. After restart,
    /// the runtime only restored one of them (`worker-survivor`); the
    /// other two are gone. A fourth handle (`worker-fresh`) showed up
    /// in the runtime registry that the IDE didn't know about (e.g.
    /// spawned cloud-side after the parent persisted).
    ///
    /// Expected post-reconcile transcript:
    ///   - survivor → `.suspended` row, "Restored from checkpoint"
    ///   - zombie1, zombie2 → `.stale` rows, "stale (process restart)"
    ///   - fresh → `.discovered` row, "Discovered runtime child during restore"
    func testSpawnSuspendKillRestartReconnectRoundTripCoversAllThreeBuckets() throws {
        // Step 1 — capture the pre-restart checkpoint. Three suspended
        // children, all known to both the parent's transcript and the
        // runtime.
        var preCrashTrace = PipelineTrace()
        for worker in ["worker-survivor", "worker-zombie1", "worker-zombie2"] {
            preCrashTrace.recordWorkerUpdate(
                workerId: worker,
                workerName: worker,
                status: "suspended",
                script: nil,
                metadata: ["child_session_id": "session-\(worker)"]
            )
        }
        let preCrashStore = TranscriptStore()
        let persistedChildren = try XCTUnwrap(SubagentCheckpointBuilder.checkpointChildren(
            trace: preCrashTrace,
            transcriptStore: preCrashStore,
            existing: nil
        ))
        XCTAssertEqual(
            Set(persistedChildren.map(\.handle)),
            Set(["worker-survivor", "worker-zombie1", "worker-zombie2"])
        )

        // Step 2 — round-trip the handles through SavedConversation's
        // JSON shape. This proves the persistence format is stable
        // across IDE restarts (matches ChatHistoryService's encoder
        // configuration).
        let saved = SavedConversation(
            id: UUID(),
            title: "parent",
            messages: [],
            children: persistedChildren
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(saved)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let reloaded = try decoder.decode(SavedConversation.self, from: data)
        let decodedChildren = try XCTUnwrap(reloaded.children)
        XCTAssertEqual(decodedChildren, persistedChildren)

        // Step 3 — fresh process boots; the runtime only restored one
        // of the three children, and a brand-new child showed up that
        // the IDE didn't know about at checkpoint time.
        let manager = ConversationManager(defaults: isolatedDefaults())
        var postRestartTrace = PipelineTrace()
        postRestartTrace.recordWorkerUpdate(
            workerId: "worker-survivor",
            workerName: "survivor",
            status: "suspended",
            script: nil,
            metadata: ["child_session_id": "session-worker-survivor"]
        )
        postRestartTrace.recordWorkerUpdate(
            workerId: "worker-fresh",
            workerName: "fresh",
            status: "running",
            script: nil,
            metadata: ["child_session_id": "session-worker-fresh"]
        )
        manager.runtimeState.pipelineTrace = postRestartTrace

        // Step 4 — drive the reconcile pass and assert every bucket
        // ends up in the transcript with the right chrome.
        manager.restoreCheckpointedSubagents(decodedChildren)

        let survivor = try XCTUnwrap(
            manager.transcriptStore.subagentSuspension(for: "worker-survivor")
        )
        XCTAssertEqual(survivor.state, .suspended)
        XCTAssertEqual(survivor.status, "suspended")
        XCTAssertEqual(survivor.reason, SubagentReconcileReason.restoredFromCheckpoint)

        for handle in ["worker-zombie1", "worker-zombie2"] {
            let stale = try XCTUnwrap(
                manager.transcriptStore.subagentSuspension(for: handle),
                "expected stale row for \(handle)"
            )
            XCTAssertEqual(stale.state, .stale)
            XCTAssertEqual(stale.status, "stale")
            XCTAssertEqual(stale.reason, SubagentReconcileReason.staleProcessRestart)
        }

        let discovered = try XCTUnwrap(
            manager.transcriptStore.subagentSuspension(for: "worker-fresh")
        )
        XCTAssertEqual(discovered.state, .discovered)
        XCTAssertEqual(discovered.status, "running")
        XCTAssertEqual(discovered.reason, SubagentReconcileReason.discoveredRuntimeChild)
    }

    /// Best-effort cloud reconcile fallback from the issue: when the
    /// cloud is unreachable, the IDE uses only local checkpoint state.
    /// Children the parent persisted but the runtime didn't restore
    /// stay rendered as stale, not erased. Mirrors AC #5.
    func testCloudUnreachableLeavesCheckpointedChildrenAsStaleNotErased() throws {
        let manager = ConversationManager(defaults: isolatedDefaults())
        manager.runtimeState.pipelineTrace = PipelineTrace()

        let checkpointed = [
            SubagentHandle(
                handle: "worker-cloud-only",
                childSessionId: "session-cloud",
                status: .suspended,
                summary: "reviewer: triage incoming PRs"
            )
        ]
        manager.restoreCheckpointedSubagents(checkpointed)

        let entry = try XCTUnwrap(
            manager.transcriptStore.subagentSuspension(for: "worker-cloud-only")
        )
        XCTAssertEqual(entry.state, .stale)
    }

    /// A discovered child must survive a *second* checkpoint pass —
    /// otherwise the next save would silently drop the IDE's knowledge
    /// of a worker the operator can still see in the sidebar. Guards
    /// the persistence-side complement of `.discovered` → checkpoint.
    func testDiscoveredChildSurvivesSubsequentCheckpoint() throws {
        let store = TranscriptStore()
        store.apply(.upsertSubagentSuspension(SubagentSuspensionEntry(
            handle: "worker-discovered",
            sessionId: "session-d",
            workerName: "planner",
            reason: SubagentReconcileReason.discoveredRuntimeChild,
            status: "running",
            state: .discovered
        )))

        let children = try XCTUnwrap(SubagentCheckpointBuilder.checkpointChildren(
            trace: nil,
            transcriptStore: store,
            existing: nil
        ))
        XCTAssertEqual(children.map(\.handle), ["worker-discovered"])
    }

    private func isolatedDefaults() -> UserDefaults {
        let suiteName = "SubagentReconnectIntegrationTests-\(UUID().uuidString)"
        let defaults = TestUserDefaults.suite(suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }
}
