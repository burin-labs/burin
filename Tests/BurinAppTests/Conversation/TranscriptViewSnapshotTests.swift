//
//  TranscriptViewSnapshotTests.swift
//  BurinAppTests
//
//  ViewInspector coverage for the shared Agent/Pair transcript scaffolding.
//

import Foundation
import BurinCore
import SwiftUI
import ViewInspector
import XCTest
@testable import BurinApp
import AcceptanceSupport

@MainActor
extension TranscriptViewSnapshotTests {
    func testCanonicalToolRowsRenderReportedOutcomes() throws {
        XCTAssertEqual(RunToolTitle.title(for: "glob"), "Find files by name")
        XCTAssertEqual(RunToolTitle.title(for: "read_file"), "Read a file or folder")
        XCTAssertEqual(RunToolTitle.title(for: "unlisted_tool"), "Unlisted tool")
        var rows: [[String: Any]] = []
        var failures: [String] = []
        for (name, kind, lifecycle, label) in [
            ("read_file", ACPToolKind.read, ToolCallLifecycle.completed, "Read"),
            ("edit", .edit, .completed, "Edit"),
            ("edit", .edit, .failed, "Edit"),
            ("edit", .edit, .stopped, "Edit")
        ] {
            let entry = ToolCallEntry(
                id: "\(name)-\(lifecycle.rawValue)", name: name, kind: kind, lifecycle: lifecycle,
                rawInput: .object(["path": .string("fixture.txt")])
            )
            let view = AgentToolCallView(entry: entry)
            let inspected = try view.inspect()
            let texts = inspected.findAll(ViewType.Text.self).compactMap { try? $0.string() }
            let images = inspected.findAll(ViewType.Image.self).compactMap { try? $0.actualImage().name() }
            if !texts.contains(label) { failures.append("\(entry.id):label") }
            if lifecycle == .failed && !images.contains("xmark.circle.fill") { failures.append("\(entry.id):failure") }
            if lifecycle == .stopped && !texts.contains(L10n.AgentSessions.stopped) { failures.append("\(entry.id):stop") }
            XCTAssertTrue(texts.contains(label), "actual row omitted \(name) label: \(texts)")
            if lifecycle == .failed { XCTAssertTrue(images.contains("xmark.circle.fill"), "\(images)") }
            if lifecycle == .stopped { XCTAssertTrue(texts.contains(L10n.AgentSessions.stopped), "\(texts)") }
            rows.append(["tool": name, "lifecycle": lifecycle.rawValue, "texts": texts, "images": images])
        }
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        let directory = root.appendingPathComponent(".build/tool-presentation-proof")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let artifact = directory.appendingPathComponent("\(UUID().uuidString).json")
        let metadata: [[String: Any]] = ToolPresentation.canonicalSurface.sorted().map { name in
            let info = ToolPresentation.info(for: name)
            let expanded = Mirror(reflecting: info).children.first {
                $0.label == "isWrite" || $0.label == "showsExpandedDetails"
            }?.value as? Bool
            return [
                "name": name, "actionLabel": info.actionLabel, "displayLabel": info.displayLabel,
                "traceLabel": info.traceLabel.map { $0 as Any } ?? NSNull(), "iconName": info.iconName,
                "fileBacked": info.fileBacked, "directoryBacked": info.directoryBacked,
                "expanded": expanded.map { $0 as Any } ?? NSNull()
            ]
        }
        XCTAssertFalse(metadata.isEmpty)
        XCTAssertTrue(metadata.allSatisfy { $0["expanded"] is Bool })
        let conversation = ConversationManager()
        for name in ["git_history", "discover_tools"] {
            conversation.transcriptStore.apply(.beginToolCall(
                toolCallId: name, name: name, kind: .other, lifecycle: .executing, startedAt: .now
            ))
        }
        let companionActions = CompanionTranscriptProjector.entries(for: conversation).filter { $0.kind == .tool }.compactMap(\.label)
        XCTAssertEqual(companionActions, ["Checking git history", "Unlocking tools"])
        let receipt: [String: Any] = ["schema": "burin.tool-presentation.native.v1", "expected": 4, "observed": rows.count, "pending": 0, "failingNames": failures, "rows": rows, "metadata": metadata, "companionActions": companionActions]
        try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys]).write(to: artifact, options: .atomic)
    }
}

@MainActor
final class TranscriptViewSnapshotTests: XCTestCase {
    func testAgentAndPairModesRenderSameCanonicalToolCallSequence() throws {
        let startedAt = Date(timeIntervalSince1970: 1_000)
        let entries = [
            ChatEntry(
                kind: .userMessage,
                text: "Update the parser",
                origin: .ideUser,
                stream: .conversation,
                timestamp: startedAt
            )
        ]
        let store = TranscriptStore()
        appendToolCall(store, id: "search-1", name: "search", kind: .search, startedAt: startedAt.addingTimeInterval(1))
        appendToolCall(store, id: "search-2", name: "search", kind: .search, startedAt: startedAt.addingTimeInterval(2))
        appendToolCall(store, id: "edit-1", name: "edit_file", kind: .edit, startedAt: startedAt.addingTimeInterval(3))

        let agentView = makeTranscriptView(prefix: "agent", entries: entries, store: store)
        let pairView = makeTranscriptView(prefix: "pair", entries: entries, store: store)

        XCTAssertEqual(try toolGroupTexts(in: agentView), try toolGroupTexts(in: pairView))
        XCTAssertEqual(try agentView.inspect().findAll(AgentToolCallGroupView.self).count, 2)
        XCTAssertEqual(try pairView.inspect().findAll(AgentToolCallGroupView.self).count, 2)
    }

    func testTranscriptViewFiltersEntriesThroughModeSlot() throws {
        let store = TranscriptStore()
        let entries = [
            ChatEntry(kind: .userMessage, text: "visible", origin: .ideUser, stream: .conversation),
            ChatEntry(kind: .userMessage, text: "hidden", origin: .transcript, stream: .conversation)
        ]
        let view = makeTranscriptView(prefix: "pair", entries: entries, store: store) { entry in
            entry.origin == .ideUser
        }

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("pair: visible"))
        XCTAssertFalse(texts.contains("pair: hidden"))
    }

    func testTranscriptViewShowsWelcomeOnlyWhenTimelineIsEmpty() throws {
        let emptyView = makeTranscriptView(prefix: "pair", entries: [], store: TranscriptStore(), showsWelcome: true)
        var texts = try emptyView.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("welcome"))

        let store = TranscriptStore()
        appendToolCall(store, id: "search-1", name: "search", kind: .search, startedAt: Date())
        let toolOnlyView = makeTranscriptView(prefix: "pair", entries: [], store: store, showsWelcome: true)
        texts = try toolOnlyView.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertFalse(texts.contains("welcome"))
        XCTAssertEqual(try toolOnlyView.inspect().findAll(AgentToolCallGroupView.self).count, 1)
    }

    func testActivityCanBeHiddenWhileProgressIsVisible() throws {
        var trace = PipelineTrace()
        trace.startPhase(name: "fill")

        let view = makeTranscriptView(
            prefix: "pair",
            entries: [],
            store: TranscriptStore(),
            isProcessing: true,
            pipelineTrace: trace,
            showsActivityWhileProcessing: false
        )

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("progress"))
        XCTAssertFalse(texts.contains("activity"))
    }

    func testHandoffEventsInterleaveWithTranscriptEntries() throws {
        let startedAt = Date(timeIntervalSince1970: 2_000)
        let store = TranscriptStore()
        store.apply(.appendHandoffEvent(HandoffEventEntry(
            handoff: AgentHandoffArtifact(
                id: "handoff-1",
                sourcePersona: "planner",
                target: AgentHandoffTarget(kind: "human", id: "reviewer", label: "Reviewer", uri: nil),
                task: "Review the migration",
                reason: "Needs human judgement"
            ),
            createdAt: startedAt.addingTimeInterval(1)
        )))

        let entries = [
            ChatEntry(
                kind: .userMessage,
                text: "before",
                origin: .ideUser,
                stream: .conversation,
                timestamp: startedAt
            ),
            ChatEntry(
                kind: .assistantText,
                text: "after",
                origin: .transcript,
                stream: .conversation,
                timestamp: startedAt.addingTimeInterval(2)
            )
        ]
        let view = makeTranscriptView(prefix: "pair", entries: entries, store: store)
        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }

        let beforeIndex: [String].Index = try XCTUnwrap(texts.firstIndex(of: "pair: before"))
        let handoffIndex: [String].Index = try XCTUnwrap(texts.firstIndex(of: "handoff:Review the migration"))
        let afterIndex: [String].Index = try XCTUnwrap(texts.firstIndex(of: "pair: after"))
        XCTAssertLessThan(beforeIndex, handoffIndex)
        XCTAssertLessThan(handoffIndex, afterIndex)
    }

    func testCompositionRunsInterleaveWithTranscriptEntries() throws {
        let startedAt = Date(timeIntervalSince1970: 3_000)
        let store = TranscriptStore()
        store.apply(.upsertCompositionRun(CompositionRunEntry(
            runID: "cmp-1",
            language: "harn",
            status: .completed,
            children: [
                CompositionChildOperationEntry(
                    runID: "cmp-1",
                    toolCallID: "tool-cmp-1",
                    toolName: "tool.search",
                    operationIndex: 0
                )
            ],
            createdAt: startedAt.addingTimeInterval(1),
            updatedAt: startedAt.addingTimeInterval(1)
        )))

        let entries = [
            ChatEntry(
                kind: .userMessage,
                text: "before",
                origin: .ideUser,
                stream: .conversation,
                timestamp: startedAt
            ),
            ChatEntry(
                kind: .assistantText,
                text: "after",
                origin: .transcript,
                stream: .conversation,
                timestamp: startedAt.addingTimeInterval(2)
            )
        ]
        let view = makeTranscriptView(prefix: "pair", entries: entries, store: store)
        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }

        let beforeIndex: [String].Index = try XCTUnwrap(texts.firstIndex(of: "pair: before"))
        let compositionIndex: [String].Index = try XCTUnwrap(texts.firstIndex(of: "composition:cmp-1:1"))
        let afterIndex: [String].Index = try XCTUnwrap(texts.firstIndex(of: "pair: after"))
        XCTAssertLessThan(beforeIndex, compositionIndex)
        XCTAssertLessThan(compositionIndex, afterIndex)
    }

    func testTranscriptProjectionRowsInterleaveWithTranscriptEntries() throws {
        let startedAt = Date(timeIntervalSince1970: 3_500)
        let store = TranscriptStore()
        store.apply(.appendTranscriptProjection(TranscriptProjectionEntry(
            policy: "clean_tool_repair",
            reason: "tool_call_repair_squashed",
            prefixHash: "sha256:abc123def456",
            keptCount: 3,
            droppedCount: 1,
            providerSafetyBlocked: false,
            createdAt: startedAt.addingTimeInterval(1)
        )))

        let entries = [
            ChatEntry(
                kind: .userMessage,
                text: "before",
                origin: .ideUser,
                stream: .conversation,
                timestamp: startedAt
            ),
            ChatEntry(
                kind: .assistantText,
                text: "after",
                origin: .transcript,
                stream: .conversation,
                timestamp: startedAt.addingTimeInterval(2)
            )
        ]
        let view = makeTranscriptView(prefix: "pair", entries: entries, store: store)
        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }

        let beforeIndex: [String].Index = try XCTUnwrap(texts.firstIndex(of: "pair: before"))
        let projectionIndex: [String].Index = try XCTUnwrap(
            texts.firstIndex(of: "projection:clean_tool_repair:abc123def456")
        )
        let afterIndex: [String].Index = try XCTUnwrap(texts.firstIndex(of: "pair: after"))
        XCTAssertLessThan(beforeIndex, projectionIndex)
        XCTAssertLessThan(projectionIndex, afterIndex)
    }

    func testSubagentSuspensionRowsRenderStatusAndControls() throws {
        let startedAt = Date(timeIntervalSince1970: 1_000)
        let store = TranscriptStore()
        store.apply(.upsertSubagentSuspension(SubagentSuspensionEntry(
            handle: "worker-abcdef123",
            sessionId: "child-session",
            workerName: "reviewer",
            reason: "waiting on review",
            conditions: .object([
                "trigger": .object([
                    "provider": .string("github"),
                    "kind": .string("pull_request"),
                    "number": .int(941)
                ])
            ]),
            state: .parked,
            createdAt: startedAt,
            updatedAt: startedAt
        )))

        let view = makeTranscriptView(prefix: "pair", entries: [], store: store)
        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("PARKED"))
        XCTAssertTrue(texts.contains("reviewer worker-a"))
        XCTAssertTrue(texts.contains("waiting on review"))
        XCTAssertTrue(texts.contains("conditions: waiting on github pull_request #941"))
        XCTAssertTrue(texts.contains("2m ago"))

        let labels = try buttonAccessibilityLabels(in: view)
        XCTAssertTrue(labels.contains("Resume subagent"))
        XCTAssertTrue(labels.contains("Cancel subagent"))
    }

    func testTerminalSubagentSuspensionRowsCollapseAfterGracePeriod() throws {
        let startedAt = Date(timeIntervalSince1970: 1_000)
        let store = TranscriptStore()
        store.apply(.upsertSubagentSuspension(SubagentSuspensionEntry(
            handle: "worker-abcdef123",
            reason: "resumed by trigger",
            state: .resumed,
            createdAt: startedAt,
            updatedAt: startedAt
        )))

        let view = makeTranscriptView(prefix: "pair", entries: [], store: store)
        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertFalse(texts.contains("RESUMED"))
        XCTAssertFalse(texts.contains("resumed by trigger"))
    }

    func testStaleSubagentSuspensionRowsRenderForgetControl() throws {
        let startedAt = Date(timeIntervalSince1970: 1_000)
        let store = TranscriptStore()
        store.apply(.upsertSubagentSuspension(SubagentSuspensionEntry(
            handle: "worker-abcdef123",
            sessionId: "child-session",
            workerName: "reviewer",
            reason: SubagentReconcileReason.staleProcessRestart,
            status: "stale",
            state: .stale,
            createdAt: startedAt,
            updatedAt: startedAt
        )))

        let view = makeTranscriptView(prefix: "pair", entries: [], store: store)
        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(texts.contains("STALE (PROCESS RESTART)"))
        XCTAssertTrue(texts.contains(SubagentReconcileReason.staleProcessRestart))
        XCTAssertTrue(texts.contains("reviewer worker-a"))

        let labels = try buttonAccessibilityLabels(in: view)
        XCTAssertTrue(labels.contains("Forget stale subagent"))
        XCTAssertFalse(labels.contains("Resume subagent"))
        XCTAssertFalse(labels.contains("Cancel subagent"))
    }

    func testHandoffEventViewRendersStructuredArtifactFields() throws {
        let view = HandoffEventView(event: HandoffEventEntry(
            handoff: AgentHandoffArtifact(
                id: "handoff-1",
                sourcePersona: "merge-captain",
                target: AgentHandoffTarget(
                    kind: "persona",
                    id: "review-captain",
                    label: "review-captain",
                    uri: nil
                ),
                task: "Review the migration",
                reason: "Needs human judgement",
                evidenceRefs: [
                    AgentHandoffEvidenceRef(label: "parser diff", path: "Sources/Parser.swift")
                ],
                openQuestions: ["Is the migration acceptable?"],
                allowedSideEffects: ["read", "comment"]
            )
        ))

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }

        XCTAssertTrue(texts.contains("merge-captain -> review-captain"))
        XCTAssertTrue(texts.contains("Review the migration"))
        XCTAssertTrue(texts.contains("Needs human judgement"))
        XCTAssertTrue(texts.contains { $0.contains("Evidence: parser diff") })
        XCTAssertTrue(texts.contains { $0.contains("Questions: Is the migration acceptable?") })
        XCTAssertTrue(texts.contains { $0.contains("Allowed: read, comment") })
    }

    func testReminderEventsInterleaveWithTranscriptEntriesInDebugMode() throws {
        try withDebugModeDefault(true) { defaults in
            let startedAt = Date(timeIntervalSince1970: 4_000)
            let store = TranscriptStore()
            store.apply(.upsertReminder(ReminderEntry(
                reminderID: "reminder-1",
                body: "Review compacted context",
                tags: ["token_pressure"],
                source: "stdlib_provider",
                roleHint: "developer",
                ttlTurnsRemaining: 2,
                dedupeKey: "token_pressure",
                createdAt: startedAt.addingTimeInterval(1)
            )))
            let entries = [
                ChatEntry(
                    kind: .userMessage,
                    text: "before",
                    origin: .ideUser,
                    stream: .conversation,
                    timestamp: startedAt
                ),
                ChatEntry(
                    kind: .assistantText,
                    text: "after",
                    origin: .transcript,
                    stream: .conversation,
                    timestamp: startedAt.addingTimeInterval(2)
                )
            ]
            let view = makeTranscriptView(
                prefix: "pair",
                entries: entries,
                store: store,
                debugModeDefaults: defaults
            )
            let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }

            let beforeIndex: [String].Index = try XCTUnwrap(texts.firstIndex(of: "pair: before"))
            let reminderIndex: [String].Index = try XCTUnwrap(
                texts.firstIndex(of: "reminder:Review compacted context")
            )
            let afterIndex: [String].Index = try XCTUnwrap(texts.firstIndex(of: "pair: after"))
            XCTAssertLessThan(beforeIndex, reminderIndex)
            XCTAssertLessThan(reminderIndex, afterIndex)
        }
    }

    func testReminderChipExpandedMetadataAndRoleHints() throws {
        for roleHint in ["system", "developer", "user_block", "ephemeral_cache"] {
            let view = ReminderChipView(reminder: ReminderEntry(
                reminderID: "reminder-\(roleHint)",
                body: "Body for \(roleHint)",
                tags: ["tag"],
                source: "hook",
                roleHint: roleHint,
                renderedRole: "developer",
                firedAtTurn: 3,
                ttlTurnsRemaining: 2,
                dedupeKey: "dedupe-\(roleHint)"
            ), initiallyExpanded: true)

            let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
            XCTAssertEqual(texts.filter { $0 == "Body for \(roleHint)" }.count, 1)
            XCTAssertTrue(texts.contains("role_hint: \(roleHint)"))
            XCTAssertTrue(texts.contains("source: hook"))
            XCTAssertTrue(texts.contains("fired_at_turn: 3"))
            XCTAssertTrue(texts.contains("ttl_turns_remaining: 2"))
            XCTAssertTrue(texts.contains("dedupe_key: dedupe-\(roleHint)"))
        }
    }

    func makeTranscriptView(
        prefix: String,
        entries: [ChatEntry],
        store: TranscriptStore,
        isProcessing: Bool = false,
        pipelineTrace: PipelineTrace? = nil,
        showsActivityWhileProcessing: Bool = true,
        showsWelcome: Bool = false,
        debugModeDefaults: UserDefaults = .standard,
        density: TranscriptDensity = .standard,
        expansion: ToolCallExpansionStore = ToolCallExpansionStore(),
        includeEntry: @escaping (ChatEntry) -> Bool = { _ in true }
    ) -> some View {
        TranscriptView(
            transcript: store,
            entries: entries,
            isProcessing: isProcessing,
            pipelineTrace: pipelineTrace,
            showsActivityWhileProcessing: showsActivityWhileProcessing,
            showsWelcome: showsWelcome,
            rowSpacing: 4,
            contentPadding: EdgeInsets(),
            debugModeDefaults: debugModeDefaults,
            density: density,
            toolCallExpansion: expansion,
            includeEntry: includeEntry,
            welcomeContent: {
                Text("welcome")
            },
            messageContent: { entry in
                Text("\(prefix): \(entry.text)")
            },
            toolCallGroupContent: { ids, forcesDetail in
                AgentToolCallGroupView(
                    store: store,
                    ids: ids,
                    expansion: expansion,
                    forceSingleCallDetail: forcesDetail
                )
            },
            compositionRunContent: { run in
                Text("composition:\(run.runID):\(run.children.count)")
            },
            supervisionEventContent: { event in
                Text("\(event.kind.rawValue):\(event.toolName)")
            },
            handoffEventContent: { event in
                Text("handoff:\(event.handoff.task)")
            },
            subagentSuspensionContent: { entry in
                SubagentSuspensionView(
                    entry: entry,
                    fixedNow: Date(timeIntervalSince1970: 1_120)
                )
            },
            channelEmitContent: { entry in
                Text("channel_emit:\(entry.eventId):\(entry.nameResolved)")
            },
            channelMatchContent: { entry in
                Text("channel_match:\(entry.eventId):\(entry.triggerId)")
            },
            drainDecisionContent: { entry in
                Text("drain:\(entry.action.rawValue):\(entry.itemId)")
            },
            projectionContent: { entry in
                Text("projection:\(entry.policy):\(entry.shortPrefixHash)")
            },
            compactionContent: { entry in
                Text("compaction:\(entry.strategy):\(entry.instructionMode)")
            },
            reminderContent: { reminder in
                Text("reminder:\(reminder.body)")
            },
            progressContent: {
                Text("progress")
            },
            activityContent: { _ in
                Text("activity")
            }
        )
        .rowStack
    }

    func appendToolCall(
        _ store: TranscriptStore,
        id: String,
        name: String,
        kind: ACPToolKind,
        startedAt: Date
    ) {
        store.apply(.beginToolCall(
            toolCallId: id,
            name: name,
            kind: kind,
            lifecycle: .executing,
            startedAt: startedAt
        ))
        store.apply(.updateToolCall(
            toolCallId: id,
            patch: ToolCallPatch(lifecycle: .completed, totalDurationMs: 120)
        ))
    }

    func toolGroupTexts<V: View>(in view: V) throws -> [[String]] {
        try view.inspect().findAll(AgentToolCallGroupView.self).map { group in
            group.findAll(ViewType.Text.self).compactMap { try? $0.string() }
        }
    }

    private func buttonAccessibilityLabels<V: View>(
        in view: V
    ) throws -> [String] {
        try view.inspect()
            .findAll(ViewType.Button.self)
            .compactMap { try? $0.accessibilityLabel().string() }
    }

    func withDebugModeDefault<T>(
        _ value: Bool?,
        body: (UserDefaults) throws -> T
    ) throws -> T {
        let key = ConversationManager.debugModeDefaultsKey
        let suiteName = "TranscriptViewSnapshotTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestUserDefaults.suite(suiteName))
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return try body(defaults)
    }
}
