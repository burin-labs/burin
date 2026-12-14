//
//  TranscriptDensityTests.swift
//  BurinCoreTests
//
//  The IDE half of docs/design/transcript-density.md, checked against the
//  acceptance list: the same three classes with the same
//  visibility per level, the grouping rule ported from the TUI, and one
//  `tui.transcriptDensity` leaf both surfaces read and write.
//

import Foundation
import XCTest
@testable import BurinCore

private final class NoticeRecordingDelegate: AgentDelegate {
    private let state = MutexBox(initialState: [TranscriptNotice]())
    var notices: [TranscriptNotice] { state.withLock { $0 } }

    func agentDidReceiveNotice(_ notice: TranscriptNotice) {
        state.withLock { $0.append(notice) }
    }
    func agentDidReceiveWarning(_ message: String) {}
    func agentDidUpdateProgress(_ progress: AgentProgress) {}
    func agentDidComplete(summary: String?) {}
    func agentDidFail(error: String) {}
}

final class TranscriptDensityTests: XCTestCase {

    // MARK: - Notice classes

    func testAnUnregisteredCodeRendersSoAbsenceNeverReadsAsHidden() {
        let notice = TranscriptNotice(text: "anything", level: .warn, code: "HARN-NEW-0001")
        XCTAssertEqual(TranscriptNoticeClass.classify(notice), .informational)
        XCTAssertTrue(notice.isVisible(at: .standard))
        XCTAssertTrue(notice.isVisible(at: .full))
        XCTAssertFalse(notice.isVisible(at: .minimal))
    }

    func testTheHandshakeCensusIsAbsentBelowFull() {
        let notice = TranscriptNotice(text: "[warn] 12 declared operations unserved", level: .warn, code: "HARN-CAP-008")
        XCTAssertEqual(TranscriptNoticeClass.classify(notice), .diagnostic)
        XCTAssertFalse(notice.isVisible(at: .minimal))
        XCTAssertFalse(notice.isVisible(at: .standard))
        XCTAssertTrue(notice.isVisible(at: .full))
    }

    func testAnErrorIsActionableEvenWhenItsCodeIsDemoted() {
        let notice = TranscriptNotice(text: "handshake failed", level: .error, code: "HARN-CAP-008")
        XCTAssertEqual(TranscriptNoticeClass.classify(notice), .actionable)
        for density in TranscriptDensity.allCases {
            XCTAssertTrue(notice.isVisible(at: density), "an error must never be hidden at \(density)")
        }
    }

    func testBurinOwnedPromotionsSurviveTheQuietestDensity() {
        for code in [TranscriptNoticeCode.burinApproval, TranscriptNoticeCode.burinSteerAccepted] {
            let notice = TranscriptNotice(text: "x", level: .info, code: code)
            XCTAssertEqual(TranscriptNoticeClass.classify(notice), .actionable, code)
            XCTAssertTrue(notice.isVisible(at: .minimal), code)
        }
    }

    func testAPromotionIsInertUnlessTheCodeIsBurinOwned() {
        // The registry rows are Burin-prefixed by construction (the codegen
        // refuses others), so the guard is exercised by classifying a Harn code
        // that shares a table shape: it must fall through to the default.
        XCTAssertTrue(TranscriptNoticeClassRegistry.promoted.allSatisfy {
            $0.code.hasPrefix(TranscriptNoticeClassRegistry.promotablePrefix)
        })
        let harn = TranscriptNotice(text: "x", level: .info, code: "HARN-APPROVAL")
        XCTAssertEqual(TranscriptNoticeClass.classify(harn), .informational)
    }

    func testOnlyWarnAndErrorLogLinesEarnANotice() {
        XCTAssertEqual(TranscriptNoticeLevel.needingAttention("warn"), .warn)
        XCTAssertEqual(TranscriptNoticeLevel.needingAttention(" Warning "), .warn)
        XCTAssertEqual(TranscriptNoticeLevel.needingAttention("ERROR"), .error)
        XCTAssertNil(TranscriptNoticeLevel.needingAttention("info"))
        XCTAssertNil(TranscriptNoticeLevel.needingAttention("debug"))
    }

    // MARK: - Exploration tools

    func testExplorationToolsMatchByNameOrSegment() {
        XCTAssertTrue(TranscriptExplorationTools.isExplorationTool("read"))
        XCTAssertTrue(TranscriptExplorationTools.isExplorationTool("Read"))
        XCTAssertTrue(TranscriptExplorationTools.isExplorationTool("mcp__fs__read_file"))
        XCTAssertTrue(TranscriptExplorationTools.isExplorationTool("code_bundle"))
        XCTAssertFalse(TranscriptExplorationTools.isExplorationTool("edit_file"))
        XCTAssertFalse(TranscriptExplorationTools.isExplorationTool("run"))
        XCTAssertFalse(TranscriptExplorationTools.isExplorationTool("readiness_probe"))
    }

    // MARK: - Grouping

    private func call(_ id: String, _ name: String, lifecycle: ToolCallLifecycle = .completed) -> ToolCallEntry {
        ToolCallEntry(id: id, name: name, lifecycle: lifecycle, startedAt: Date(timeIntervalSince1970: 1_000))
    }

    private func groups(
        _ slots: [TranscriptDensityProjection.Slot<String>],
        density: TranscriptDensity
    ) -> [[String]] {
        TranscriptDensityProjection.project(slots, density: density).map { block in
            switch block {
            case .toolGroup(_, let entries): return entries.map(\.id)
            case .other(let marker): return ["<\(marker)>"]
            }
        }
    }

    func testSevenReadsBrokenByAMessageRenderAsTwoGroups() {
        var slots: [TranscriptDensityProjection.Slot<String>] = []
        for index in 0..<4 { slots.append(.toolCall(call("r\(index)", "read"))) }
        slots.append(.other("assistant"))
        for index in 4..<7 { slots.append(.toolCall(call("r\(index)", "read"))) }

        XCTAssertEqual(
            groups(slots, density: .standard),
            [["r0", "r1", "r2", "r3"], ["<assistant>"], ["r4", "r5", "r6"]]
        )
    }

    func testAFailedCallInTheMiddleOfARunIsNeverInsideAGroup() {
        let slots: [TranscriptDensityProjection.Slot<String>] = [
            .toolCall(call("a", "read")),
            .toolCall(call("b", "read", lifecycle: .failed)),
            .toolCall(call("c", "read"))
        ]
        for density in TranscriptDensity.allCases {
            let result = groups(slots, density: density)
            XCTAssertTrue(result.contains(["b"]), "\(density): \(result)")
        }
        XCTAssertEqual(groups(slots, density: .standard), [["a"], ["b"], ["c"]])
    }

    func testStandardFoldsExplorationAcrossNamesAndKeepsWorkSolitary() {
        let slots: [TranscriptDensityProjection.Slot<String>] = [
            .toolCall(call("a", "read")),
            .toolCall(call("b", "search")),
            .toolCall(call("c", "glob")),
            .toolCall(call("d", "edit_file")),
            .toolCall(call("e", "edit_file"))
        ]
        XCTAssertEqual(groups(slots, density: .standard), [["a", "b", "c"], ["d"], ["e"]])
    }

    /// A beta tester's turn: look, emit_plan, two reads, an edit, look, four
    /// runs. One row per call buried the edit; the edit must stay its own row.
    func testStandardFoldsRoutineWorkWithExplorationAroundAnEdit() {
        let names = ["look", "emit_plan", "read", "read", "edit", "look", "run", "run", "run", "run"]
        let slots = names.enumerated().map { index, name in
            TranscriptDensityProjection.Slot<String>.toolCall(call("c\(index)", name))
        }
        XCTAssertEqual(
            groups(slots, density: .standard),
            [["c0", "c1", "c2", "c3"], ["c4"], ["c5", "c6", "c7", "c8", "c9"]]
        )
        XCTAssertFalse(TranscriptRoutineTools.isRoutineTool("run_codemod"))
        let summary = TranscriptActivitySummary.label(for: (5...9).map { call("c\($0)", names[$0]) })
        XCTAssertEqual(summary, "Read 1 file, ran 4 commands")
    }

    /// A command that ran and failed still arrives as lifecycle `.completed`;
    /// the failure is in its command summary. A fold must never hide it.
    func testACompletedCommandThatFailedKeepsItsOwnRowBetweenSuccessfulRuns() {
        let outcomes: [(String, CommandLifecycleSummary)] = [
            ("exit1", CommandLifecycleSummary(status: "completed", exitCode: 1)),
            ("timeout", CommandLifecycleSummary(status: "timed_out", timedOut: true)),
            ("killed", CommandLifecycleSummary(status: "killed", signal: 9, killed: true)),
            ("blocked", CommandLifecycleSummary(status: "blocked"))
        ]
        for (label, summary) in outcomes {
            for name in ["run", "verify", "poll_command", "wait_command"] {
                var bad = call("bad", name)
                bad.command = summary
                let slots: [TranscriptDensityProjection.Slot<String>] = [
                    .toolCall(call("a", "run")),
                    .toolCall(call("b", "run")),
                    .toolCall(bad),
                    .toolCall(call("c", "run")),
                    .toolCall(call("d", "run"))
                ]
                XCTAssertEqual(
                    groups(slots, density: .standard),
                    [["a", "b"], ["bad"], ["c", "d"]],
                    "\(label) \(name) must keep its own row"
                )
            }
        }
    }

    func testSuccessfulCommandsStillFoldWithAnExitZeroSummary() {
        var ok = call("b", "run")
        ok.command = CommandLifecycleSummary(status: "completed", exitCode: 0)
        let slots: [TranscriptDensityProjection.Slot<String>] = [
            .toolCall(call("a", "run")),
            .toolCall(ok),
            .toolCall(call("c", "verify"))
        ]
        XCTAssertEqual(groups(slots, density: .standard), [["a", "b", "c"]])
    }

    func testMinimalGroupsByNameAndFullNeverGroups() {
        let slots: [TranscriptDensityProjection.Slot<String>] = [
            .toolCall(call("a", "read")),
            .toolCall(call("b", "search")),
            .toolCall(call("c", "edit_file")),
            .toolCall(call("d", "Edit_File"))
        ]
        XCTAssertEqual(groups(slots, density: .minimal), [["a"], ["b"], ["c", "d"]])
        XCTAssertEqual(groups(slots, density: .full), [["a"], ["b"], ["c"], ["d"]])
    }

    func testPinnedCallsBreakGroupsAtEveryDensity() {
        let slots: [TranscriptDensityProjection.Slot<String>] = [
            .toolCall(call("a", "read")),
            .toolCall(call("b", "read")),
            .toolCall(call("c", "read"))
        ]

        for density in TranscriptDensity.allCases {
            let blocks = TranscriptDensityProjection.project(
                slots,
                density: density,
                pinnedToolCallIDs: ["b"]
            )
            XCTAssertEqual(blocks.count, 3, "\(density)")
            guard case .toolGroup(_, let entries) = blocks[1], entries.count == 1 else {
                return XCTFail("pinned call was not projected directly at \(density)")
            }
            XCTAssertEqual(entries[0].id, "b")
        }
    }

    // MARK: - Ingress

    /// A Harn `log` frame at warn level reaches the host as a typed notice with
    /// its `fields.code`, so the density filter has something to classify. Info
    /// stays in stderr; the message text is never parsed for a code.
    func testWarnLogFramesArriveAsCodedNoticesAndInfoDoesNot() {
        let delegate = NoticeRecordingDelegate()
        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("density-ingress-\(UUID().uuidString)").path
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        ctx.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        let server = HarnHostServer(
            context: ctx,
            environment: MinimalAgentEnvironment(projectRoot: projectRoot),
            delegate: delegate,
            pipelineBridge: bridge
        )

        // Harn's bridge emits every log field under `_meta.harn`
        // (`crates/harn-serve/src/adapters/acp/bridge.rs::send_log`).
        func log(_ fields: [String: ACPValue]) -> ACPValue {
            .object([
                "sessionUpdate": .string("log"),
                "_meta": .object(["harn": .object(fields)])
            ])
        }
        server.handleNotification(method: "session/update", params: log([
            "level": .string("warn"),
            "message": .string("12 declared operations are not served by this host"),
            "fields": .object(["code": .string("HARN-CAP-008")])
        ]))
        server.handleNotification(method: "session/update", params: log([
            "level": .string("info"),
            "message": .string("HARN-XYZ-001 chatter"),
            "fields": .object(["code": .string("HARN-XYZ-001")])
        ]))
        server.handleNotification(method: "session/update", params: log([
            "level": .string("error"),
            "message": .string("HARN-CAP-008 boom")
        ]))

        XCTAssertEqual(delegate.notices.map(\.code), ["HARN-CAP-008", nil])
        XCTAssertEqual(delegate.notices.map(\.level), [.warn, .error])
        XCTAssertEqual(delegate.notices.first?.text, "[warn] 12 declared operations are not served by this host")
        XCTAssertFalse(delegate.notices[0].isVisible(at: .standard))
        XCTAssertTrue(delegate.notices[0].isVisible(at: .full))
        XCTAssertTrue(delegate.notices[1].isVisible(at: .minimal), "an uncoded error is still actionable")
    }

    // MARK: - Persistence

    func testTheLeafRoundTripsWithTheTerminalAppsSpelling() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("transcript-density-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("config.json").path

        XCTAssertEqual(TranscriptDensitySettings.load(path: path), .standard, "absent file is the default")

        // Written by the TUI, alongside keys the desktop app knows nothing about.
        let tuiWritten = """
        {"tui":{"transcriptDensity":"full","accessibilityMode":true},"lane":{"x":1}}
        """
        try tuiWritten.write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertEqual(TranscriptDensitySettings.load(path: path), .full)

        try TranscriptDensitySettings.persist(.minimal, path: path)
        XCTAssertEqual(TranscriptDensitySettings.load(path: path), .minimal)

        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let tui = try XCTUnwrap(root["tui"] as? [String: Any])
        XCTAssertEqual(tui["accessibilityMode"] as? Bool, true, "sibling leaf survives")
        XCTAssertEqual((root["lane"] as? [String: Any])?["x"] as? Int, 1, "sibling block survives")
    }

    func testAnUnrecognisedSpellingReadsAsTheDefault() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("transcript-density-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("config.json").path
        try #"{"tui":{"transcriptDensity":"verbose"}}"#.write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertEqual(TranscriptDensitySettings.load(path: path), .standard)
    }
}
