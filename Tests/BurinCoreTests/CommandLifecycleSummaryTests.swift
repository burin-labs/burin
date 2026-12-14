//
//  CommandLifecycleSummaryTests.swift
//  BurinCoreTests
//
//  Verifies the v2 command-runner envelope decoder on
//  `TranscriptACPRouter`:
//  - completed envelope populates pid, duration, exit, output paths
//  - running envelope keeps the entry visible with a handle for cancel
//  - timed_out / killed / blocked / spawn_failed map to the right
//    `displayStatus` and pass through `timed_out` / `killed` flags
//  - non-v2 rawOutput leaves `command` nil
//

import XCTest
@testable import BurinCore

final class CommandLifecycleSummaryTests: XCTestCase {

    private func makeRouter() -> (TranscriptACPRouter, TranscriptStore) {
        let store = TranscriptStore()
        return (TranscriptACPRouter(store: store), store)
    }

    /// Builds a v2 envelope object literal for the rawOutput field.
    private func v2Envelope(
        commandID: String = "cmd_test",
        status: String,
        pid: Int? = 12_345,
        handleID: String? = nil,
        durationMs: Int? = 240,
        exitCode: Int? = 0,
        timedOut: Bool = false,
        killed: Bool = false,
        outputPath: String? = "/tmp/burin/out.txt",
        lineCount: Int? = 12,
        byteCount: Int? = 800,
        command: String? = "npm test",
        shellID: String? = "zsh",
        sandbox: ACPValue = .object(["kind": .string("none"), "enforced": .bool(false)])
    ) -> ACPValue {
        var obj: [String: ACPValue] = [
            "command_id": .string(commandID),
            "audit_id": .string("audit_test"),
            "status": .string(status),
            "timed_out": .bool(timedOut),
            "killed": .bool(killed),
            "sandbox": sandbox,
            "mode": .string("shell"),
            "env_mode": .string("inherit_clean"),
            "shell": .object([
                "id": .string(shellID ?? "zsh"),
                "label": .string("zsh"),
                "path": .string("/bin/zsh"),
                "platform": .string("darwin"),
                "available": .bool(true),
                "supports_login": .bool(true),
                "supports_interactive": .bool(false),
                "default_args": .array([]),
                "login_args": .array([]),
                "source": .string("default")
            ])
        ]
        if let pid { obj["pid"] = .int(pid) } else { obj["pid"] = .null }
        if let handleID { obj["handle_id"] = .string(handleID) } else { obj["handle_id"] = .null }
        if let durationMs { obj["duration_ms"] = .int(durationMs) }
        if let exitCode { obj["exit_code"] = .int(exitCode) }
        if let outputPath {
            obj["output_path"] = .string(outputPath)
            obj["stdout_path"] = .string(outputPath)
            obj["stderr_path"] = .string(outputPath + ".stderr")
        }
        if let lineCount { obj["line_count"] = .int(lineCount) }
        if let byteCount { obj["byte_count"] = .int(byteCount) }
        if let command { obj["command"] = .string(command) }
        return .object(obj)
    }

    private func runCompletedEnvelope(
        toolCallId: String = "tc_run_1",
        rawOutput: ACPValue
    ) -> ToolCallEntry? {
        let (router, store) = makeRouter()
        router.route(updateType: "tool_call",
                     envelope: ["toolCallId": .string(toolCallId), "name": .string("run")])
        router.route(updateType: "tool_call_update",
                     envelope: [
                        "toolCallId": .string(toolCallId),
                        "status": .string("completed"),
                        "rawOutput": rawOutput
                     ])
        return store.toolCall(for: toolCallId)
    }

    // MARK: - Successful completed envelope

    func testCompletedEnvelopePopulatesAllFields() throws {
        let entry = try XCTUnwrap(
            runCompletedEnvelope(rawOutput: v2Envelope(status: "completed"))
        )
        let summary = try XCTUnwrap(entry.command)
        XCTAssertEqual(summary.status, "completed")
        XCTAssertEqual(summary.commandID, "cmd_test")
        XCTAssertEqual(summary.pid, 12_345)
        XCTAssertEqual(summary.durationMs, 240)
        XCTAssertEqual(summary.exitCode, 0)
        XCTAssertEqual(summary.outputPath, "/tmp/burin/out.txt")
        XCTAssertEqual(summary.lineCount, 12)
        XCTAssertEqual(summary.byteCount, 800)
        XCTAssertEqual(summary.displayCommand, "npm test")
        XCTAssertEqual(summary.shellID, "zsh")
        XCTAssertEqual(summary.mode, "shell")
        XCTAssertFalse(summary.timedOut)
        XCTAssertFalse(summary.killed)
        XCTAssertFalse(summary.displayStatus.isEmpty)
        XCTAssertFalse(summary.isBackgroundRunning)
    }

    // MARK: - Background running envelope

    func testRunningEnvelopeWithHandleEnablesCancelAffordance() throws {
        let entry = try XCTUnwrap(
            runCompletedEnvelope(rawOutput: v2Envelope(
                status: "running",
                pid: 999,
                handleID: "hto-deadbeef-7"
            ))
        )
        let summary = try XCTUnwrap(entry.command)
        XCTAssertEqual(summary.status, "running")
        XCTAssertEqual(summary.handleID, "hto-deadbeef-7")
        XCTAssertEqual(summary.pid, 999)
        XCTAssertTrue(summary.isBackgroundRunning,
                      "running + non-empty handle_id should enable the cancel button")
        XCTAssertFalse(summary.displayStatus.isEmpty)
    }

    func testRunningEnvelopeWithoutHandleDoesNotEnableCancel() throws {
        // Defensive: if handle_id is null the cancel button should
        // stay hidden. (Shouldn't happen in practice but harn could
        // emit a transitional `running` envelope before allocating
        // the handle.)
        let entry = try XCTUnwrap(
            runCompletedEnvelope(rawOutput: v2Envelope(status: "running", handleID: nil))
        )
        let summary = try XCTUnwrap(entry.command)
        XCTAssertEqual(summary.status, "running")
        XCTAssertNil(summary.handleID)
        XCTAssertFalse(summary.isBackgroundRunning)
    }

    // MARK: - Terminal v2 statuses

    func testTimedOutEnvelopePreservesFlagAndStatus() throws {
        let entry = try XCTUnwrap(
            runCompletedEnvelope(rawOutput: v2Envelope(
                status: "timed_out", exitCode: -1, timedOut: true, killed: true
            ))
        )
        let summary = try XCTUnwrap(entry.command)
        XCTAssertEqual(summary.status, "timed_out")
        XCTAssertFalse(summary.displayStatus.isEmpty)
        XCTAssertTrue(summary.timedOut)
        XCTAssertTrue(summary.killed)
    }

    func testKilledEnvelopeIsDistinctFromCompletedExitCode() throws {
        let entry = try XCTUnwrap(
            runCompletedEnvelope(rawOutput: v2Envelope(
                status: "killed", exitCode: -1, killed: true
            ))
        )
        let summary = try XCTUnwrap(entry.command)
        XCTAssertEqual(summary.status, "killed")
        XCTAssertTrue(summary.killed)
    }

    func testBlockedEnvelopeKeepsCommandSummaryOnFailure() throws {
        // A `blocked` status comes through as a *failed* tool call
        // (the run wrapper turns the policy denial into a tool_error)
        // — the envelope should still ride through to the summary so
        // renderers show the policy reason.
        let (router, store) = makeRouter()
        let tcId = "blocked-1"
        router.route(updateType: "tool_call",
                     envelope: ["toolCallId": .string(tcId), "name": .string("run")])
        let envelope: ACPValue = v2Envelope(
            status: "blocked",
            pid: nil, durationMs: 0, exitCode: -1, outputPath: nil,
            lineCount: 0, byteCount: 0
        )
        router.route(updateType: "tool_call_update",
                     envelope: [
                        "toolCallId": .string(tcId),
                        "status": .string("failed"),
                        "errorCategory": .string("tool_error"),
                        "error": .string("blocked by deny pattern"),
                        "rawOutput": envelope
                     ])
        let entry = try XCTUnwrap(store.toolCall(for: tcId))
        XCTAssertEqual(entry.lifecycle, .failed)
        XCTAssertEqual(entry.command?.status, "blocked")
        XCTAssertEqual(entry.error?.message, "blocked by deny pattern")
    }

    func testSpawnFailedEnvelopeDisplayStatus() throws {
        let entry = try XCTUnwrap(
            runCompletedEnvelope(rawOutput: v2Envelope(status: "spawn_failed", exitCode: -1))
        )
        XCTAssertEqual(entry.command?.status, "spawn_failed")
    }

    // MARK: - Forgiveness for unknown / future statuses

    func testUnknownStatusFallsThroughVerbatim() throws {
        let entry = try XCTUnwrap(
            runCompletedEnvelope(rawOutput: v2Envelope(status: "queued_for_remote"))
        )
        XCTAssertEqual(entry.command?.status, "queued_for_remote")
        XCTAssertEqual(entry.command?.displayStatus, "queued_for_remote")
    }

    // MARK: - Non-v2 rawOutput

    func testNonV2RawOutputLeavesCommandNil() throws {
        let entry = try XCTUnwrap(
            runCompletedEnvelope(rawOutput: .object(["data": .string("just a search hit")]))
        )
        XCTAssertNil(entry.command)
    }

    func testStringRawOutputLeavesCommandNil() throws {
        let entry = try XCTUnwrap(
            runCompletedEnvelope(rawOutput: .string("read-file content"))
        )
        XCTAssertNil(entry.command)
    }

    // MARK: - Inline preview composition

    func testInlinePreviewIsComposedFromStdoutStderr() throws {
        var envelope = v2Envelope(status: "completed").objectValue ?? [:]
        envelope["stdout"] = .string("ok\n")
        envelope["stderr"] = .string("warning: deprecated")
        let entry = try XCTUnwrap(
            runCompletedEnvelope(rawOutput: .object(envelope))
        )
        let preview = try XCTUnwrap(entry.command?.inlinePreview)
        XCTAssertTrue(preview.contains("ok"))
        XCTAssertTrue(preview.contains("warning"))
    }

    // MARK: - Sandbox metadata

    func testSandboxKindAndEnforcedFlagSurface() throws {
        let envelope = v2Envelope(
            status: "completed",
            sandbox: .object([
                "kind": .string("sandbox-exec"),
                "enforced": .bool(true)
            ])
        )
        let entry = try XCTUnwrap(runCompletedEnvelope(rawOutput: envelope))
        XCTAssertEqual(entry.command?.sandboxKind, "sandbox-exec")
        XCTAssertEqual(entry.command?.sandboxEnforced, true)
    }
}
