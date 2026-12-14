//
//  StudioReplayTests.swift
//  BurinAppTests
//

import XCTest
@testable import BurinApp

final class StudioReplayTests: XCTestCase {
    /// Harn refuses an edit unless file, revision, recorded position and the
    /// whole recorded text all match, and it must start from the run's origin.
    func testStagedEditsBecomeHarnSourceEditsAndUnplaceableOnesAreRefused() throws {
        var changeSet = PromptChangeSet()
        changeSet.stage(.init(
            templatePath: "/p/system.harn.prompt", templateURI: "/p/system.harn.prompt", templateRevision: "rev1",
            renderID: "r1", outputStart: 25, original: "Follow every rule exactly.", replacement: "Follow every rule.",
            templateLine: 3, templateColumn: 1, spanBytes: 26
        ))
        let json = try JSONSerialization.jsonObject(with: changeSet.branchEditsJSON()) as? [[String: Any]]
        XCTAssertEqual(json?.count, 1)
        let edit = try XCTUnwrap(json?.first)
        XCTAssertEqual(edit as NSDictionary, [
            "template_uri": "/p/system.harn.prompt", "template_revision": "rev1", "line": 3, "column": 1,
            "original": "Follow every rule exactly.", "replacement": "Follow every rule.", "activation": "origin"
        ] as NSDictionary)

        // No recorded position: Harn would refuse it, so the IDE says why first.
        var unplaced = PromptChangeSet()
        unplaced.stage(.init(
            templatePath: nil, templateURI: "/p/a.harn.prompt", templateRevision: "rev1", renderID: "r1",
            outputStart: 0, original: "alpha", replacement: "beta"
        ))
        XCTAssertThrowsError(try unplaced.branchEditsJSON()) { error in
            XCTAssertTrue((error as? StudioReplayRefusal)?.message.contains("can't be replayed") == true, "\(error)")
        }

        // A piece of a recorded span is not the span Harn would match.
        var partial = PromptChangeSet()
        partial.stage(.init(
            templatePath: nil, templateURI: "/p/a.harn.prompt", templateRevision: "rev1", renderID: "r1",
            outputStart: 0, original: "alpha", replacement: "beta", templateLine: 1, templateColumn: 1, spanBytes: 11
        ))
        XCTAssertThrowsError(try partial.branchEditsJSON())
    }

    /// The headless run writes Harn's divergence to studio-result.json and may
    /// still exit 0. That must read as a refusal, never as a finished replay.
    func testResultFileDivergenceIsARefusalEvenOnAZeroExit() throws {
        let diverged = Data("""
        {"schema":"burin.studio_result.v1","workspace":"/tmp/w","tape":"/tmp/b/run.tape","recording_error":null,
         "planned":{"live_after_calls":2,"first_live_call":3,"planned_from_edits":true},
         "branch":{"prompt_edits":[],"live_after_calls":2,"served_calls":0,"served_tool_calls":0,
           "applied_file_effects":0,"served_reads":4,"live_calls":0,"live_cache_reads":0,
           "external_state_writes":[],
           "divergence":{"call":1,"what":"request","detail":"model call 1 request differs from the recording"}}}
        """.utf8)
        let result = try StudioRunResult.decode(diverged)
        XCTAssertEqual(result.planned?.firstLiveCall, 3)
        XCTAssertEqual(
            StudioReplayOutcome.classify(result: result, exitCode: 0, stopped: false, output: ""),
            .diverged(.init(call: 1, what: "request", detail: "model call 1 request differs from the recording"))
        )

        // No branch report at all is a failure, not a quiet success.
        let empty = try StudioRunResult.decode(Data(#"{"schema":"burin.studio_result.v1","branch":null}"#.utf8))
        guard case .failed = StudioReplayOutcome.classify(result: empty, exitCode: 0, stopped: false, output: "") else {
            return XCTFail("a missing branch report must fail")
        }
        guard case .failed(let message) = StudioReplayOutcome.classify(
            result: nil, exitCode: 2, stopped: false, output: #"{"error":"no provider key for anthropic"}"#
        ) else { return XCTFail("a missing result file must fail") }
        XCTAssertEqual(message, "no provider key for anthropic")

        // A replay whose commands were refused shows the engine's plain words, not Harn's.
        let refused = try StudioRunResult.decode(Data(#"""
        {"schema":"burin.studio_result.v1","branch":{"live_after_calls":0,"served_calls":0,"served_tool_calls":0,"applied_file_effects":0,"served_reads":0,"live_calls":3,"external_state_writes":[],"divergence":null},"replay_refusal":{"message":"Replay can't run commands for this recording on this Mac. Re-record the task with this version of Burin.","diagnostic":"live commands in a relocated replay workspace require an enforced filesystem namespace on this host"}}
        """#.utf8))
        XCTAssertEqual(
            StudioReplayOutcome.classify(result: refused, exitCode: 0, stopped: false, output: ""),
            .failed("Replay can't run commands for this recording on this Mac. Re-record the task with this version of Burin.")
        )
    }

    /// Without Harn's branch report nobody knows which calls came from the
    /// recording, so no call may read as live and no answer as unchanged.
    func testMissingResultClaimsNoSourceOrAgreement() throws {
        let tape = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/run-tape-prompt-spans/run.tape")
        let timeline = try RunTimeline.index(tapeAt: tape)
        XCTAssertFalse(timeline.modelCalls.isEmpty)
        let failed = StudioReplayOutcome.failed("crashed")

        let unknown = StudioRunComparison.build(original: timeline, replay: timeline, result: nil, outcome: failed)
        XCTAssertEqual(Set(unknown.calls.map(\.source)), [.unknown])
        XCTAssertFalse(unknown.sourcesKnown)

        // The same runs with a report that served nothing do read as live.
        let report = try StudioRunResult.decode(Data("""
        {"schema":"burin.studio_result.v1","branch":{"live_after_calls":0,"served_calls":0,"served_tool_calls":0,
          "applied_file_effects":0,"served_reads":0,"live_calls":1,"external_state_writes":[],"divergence":null}}
        """.utf8))
        let known = StudioRunComparison.build(original: timeline, replay: timeline, result: report, outcome: failed)
        XCTAssertEqual(Set(known.calls.map(\.source)), [.live])
        XCTAssertTrue(known.sourcesKnown)
    }

    /// A result from a newer or unknown writer is unreadable, never read as v1.
    func testResultFileRejectsUnknownSchema() {
        for schema in ["burin.studio_result.v2", "something.else", ""] {
            XCTAssertThrowsError(try StudioRunResult.decode(Data(#"{"schema":"\#(schema)","branch":null}"#.utf8)), schema)
        }
        XCTAssertThrowsError(try StudioRunResult.decode(Data(#"{"branch":null}"#.utf8)))
    }

    /// The engine writes the check in snake_case; a timed-out check and a run
    /// with no check must never read as a pass, and a check that passed on the
    /// untouched project must reach the warning.
    func testResultFileCheckReadsTheEnginesWireShape() throws {
        let checked = try StudioRunResult.decode(Data(#"""
        {"schema":"burin.studio_result.v1","branch":null,"wall_ms":85817,"cost_usd":0.0075,"unchecked":null,
         "check":{"command":"go test ./...","status":"timed_out","exit_code":null,"check_ms":600000,"output_tail":"slow"},
         "check_before":{"command":"go test ./...","status":"passed","exit_code":0,"check_ms":9,"output_tail":"ok"}}
        """#.utf8))
        XCTAssertEqual(checked.check?.status, .timedOut)
        XCTAssertTrue(checked.checkPassedBefore)
        XCTAssertEqual(checked.wallMs, 85817)
        XCTAssertEqual(checked.costUSD, 0.0075)
        XCTAssertEqual(StudioCheckWords.words(checked.check, unchecked: nil), "Check timed out")
        let unchecked = try StudioRunResult.decode(Data(#"""
        {"schema":"burin.studio_result.v1","branch":null,"check":null,"unchecked":"no_check","wall_ms":1,"cost_usd":null}
        """#.utf8))
        XCTAssertNil(unchecked.check)
        XCTAssertFalse(unchecked.checkPassedBefore)
        XCTAssertEqual(StudioCheckWords.words(unchecked.check, unchecked: unchecked.unchecked), "No check")
    }

    /// The compare shows one unified diff: unchanged lines stay in place
    /// between the original's removed lines and the replay's added ones.
    func testAnswerDiffKeepsUnchangedLinesInOrder() {
        let lines = StudioAnswerDiff.lines(original: "Read go.mod\nSearch the workspace\nDone", replay: "Read go.mod\nRead slug.go\nDone")
        XCTAssertEqual(lines.map(\.kind), [.same, .removed, .added, .same])
        XCTAssertEqual(lines.map(\.text), ["Read go.mod", "Search the workspace", "Read slug.go", "Done"])
        XCTAssertEqual(StudioAnswerDiff.lines(original: "a", replay: "a").map(\.kind), [.same])
    }
}
