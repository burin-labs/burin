import Foundation
import XCTest
@testable import BurinCore

final class FirstRunGauntletCompletionTests: XCTestCase {
    func testCanceledTurnCannotPassAfterWritingItsArtifact() throws {
        try assertOutcome(completed: false, canceled: true, expectedCause: .turnDidNotFinish)
    }

    func testUnfinishedTurnCannotPassAfterWritingItsArtifact() throws {
        try assertOutcome(completed: false, canceled: false, expectedCause: .turnDidNotFinish)
    }

    func testLateCompletionCannotEraseCancellation() throws {
        try assertOutcome(completed: true, canceled: true, expectedCause: .turnDidNotFinish)
    }

    func testNaturallyCompletedTurnPasses() throws {
        try assertOutcome(completed: true, canceled: false, expectedCause: nil)
    }

    func testArtifactFailureKeepsItsSpecificCause() throws {
        try assertOutcome(
            completed: false, canceled: true, writeArtifact: false,
            expectedCause: .turnToolCallHadNoEffect
        )
    }

    /// A `--project` checkout may already hold files from a crashed run, or the
    /// user's own files with the old fixed names. Neither can pass for this
    /// run's build, and cleanup must leave both alone.
    func testStaleBuildFilesNeitherPassNorGetDeleted() throws {
        let project = FileManager.default.temporaryDirectory
            .appendingPathComponent("gauntlet-stale-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project) }
        let staleBuild = project.appendingPathComponent("gauntlet-build.txt")
        let userMakefile = project.appendingPathComponent("gauntlet.mk")
        try "built\n".write(to: staleBuild, atomically: true, encoding: .utf8)
        try "all:\n".write(to: userMakefile, atomically: true, encoding: .utf8)

        let workspace = try FirstRunGauntletWorkspace(projectRoot: project.path)
        XCTAssertFalse(workspace.buildArtifactWasCreated(), "a leftover build file passed for this run's build")
        XCTAssertNotEqual((workspace.buildArtifactPath as NSString).lastPathComponent, "gauntlet-build.txt")
        workspace.cleanUp()
        XCTAssertTrue(FileManager.default.fileExists(atPath: staleBuild.path), "cleanup deleted a file it did not create")
        XCTAssertTrue(FileManager.default.fileExists(atPath: userMakefile.path), "cleanup deleted a file it did not create")
    }

    func testEveryMissingAgentSettingFailsWithItsName() throws {
        for key in AgentSettings.pipelineInputKeys {
            let outcome = try assertOutcome(
                completed: true, canceled: false,
                inputKeys: AgentSettings.pipelineInputKeys.subtracting([key]).sorted(),
                expectedCause: .pipelineInputNotDelivered
            )
            XCTAssertTrue(outcome.detail.contains(key), outcome.detail)
        }
    }

    func testMissingInputAndMissingReceiptDoNotReadAsMeasuredEmpty() throws {
        let missingInput = try assertOutcome(
            completed: true, canceled: false, inputKeys: nil,
            expectedCause: .pipelineInputNotDelivered
        )
        XCTAssertEqual(missingInput.facts["pipeline_input_keys"], "unmeasured")
        let emptyInput = try assertOutcome(
            completed: true, canceled: false, inputKeys: [],
            expectedCause: .pipelineInputNotDelivered
        )
        XCTAssertEqual(emptyInput.facts["pipeline_input_keys"], "[]")
        let missingDecision = try assertOutcome(
            completed: true, canceled: false, completionAccepted: nil,
            expectedCause: .completionDecisionNotObserved
        )
        XCTAssertEqual(missingDecision.facts["completion_accepted"], "unmeasured")
    }

    func testARefusedCompletionCannotPassTheFirstTurn() throws {
        try assertOutcome(
            completed: true, canceled: false, completionAccepted: false,
            expectedCause: .completionDecisionNotObserved
        )
    }

    @discardableResult
    private func assertOutcome(
        completed: Bool, canceled: Bool, writeArtifact: Bool = true,
        inputKeys: [String]? = AgentSettings.pipelineInputKeys.sorted(),
        completionAccepted: Bool? = true,
        expectedCause: FirstRunGauntletCause?, file: StaticString = #filePath, line: UInt = #line
    ) throws -> FirstRunGauntlet.StageOutcome {
        let workspace = try FirstRunGauntletWorkspace(projectRoot: nil)
        defer { workspace.cleanUp() }
        if writeArtifact {
            try workspace.expectedArtifactContents.write(
                toFile: workspace.expectedArtifactPath, atomically: true, encoding: .utf8
            )
        }
        let transcript = TranscriptStore()
        transcript.apply(.beginToolCall(
            toolCallId: "artifact-write", name: "edit", kind: .edit,
            lifecycle: .completed, startedAt: Date()
        ))
        let recorder = FirstRunGauntletRecorder()
        var receipt: [String: ACPValue] = [
            "stop_decision": .object(["accepted": .bool(true)]),
            "gate_passed": .bool(true),
            "product_session": .object(["any_verification_ran": .bool(true)])
        ]
        receipt["stop_decision"] = completionAccepted.map { .object(["accepted": .bool($0)]) }
        recorder.recordSessionInput(keys: inputKeys, receipt: HarnCompletionReceiptVerdict(receipt: receipt))
        if canceled { recorder.agentDidCancel() }
        if completed { recorder.agentDidComplete(summary: "Created the artifact.") }

        let outcome = FirstRunGauntlet(options: .init()).firstTurnOutcome(
            workspace: workspace, recorder: recorder, transcript: transcript
        )

        XCTAssertEqual(outcome.status, expectedCause == nil ? .passed : .failed, file: file, line: line)
        XCTAssertEqual(outcome.cause, expectedCause, file: file, line: line)
        XCTAssertEqual(outcome.facts["completed"], String(completed), file: file, line: line)
        XCTAssertEqual(outcome.facts["canceled"], String(canceled), file: file, line: line)
        XCTAssertEqual(outcome.facts["artifact_written"], String(writeArtifact), file: file, line: line)
        XCTAssertEqual(outcome.facts["tool_calls_transcribed"], "1", file: file, line: line)
        return outcome
    }
}
