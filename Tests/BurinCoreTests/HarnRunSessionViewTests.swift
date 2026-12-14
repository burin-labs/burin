@testable import BurinCore
import Foundation
import XCTest

final class HarnRunSessionViewTests: XCTestCase {
    func testBothDefaultSessionReadersRetainTimeoutDiagnostics() throws {
        let fixture = try SubprocessCaptureFixture(body: """
        sys.stderr.write("partial-view-diagnostic")
        sys.stderr.flush()
        threading.Event().wait()
        """)
        defer { fixture.remove() }
        let loader = HarnRunSessionViewLoader(binaryResolver: { _ in fixture.executable.path })
        for session in [false, true] {
            XCTAssertThrowsError(try {
                if session {
                    _ = try loader.sessionView(path: "fixture", projectRoot: fixture.directory.path, timeoutSeconds: 1)
                } else {
                    _ = try loader.runView(path: "fixture", projectRoot: fixture.directory.path, timeoutSeconds: 1)
                }
            }()) { error in
                guard case let .commandFailed(arguments, exitCode, output) = error as? HarnRunSessionViewLoaderError else {
                    return XCTFail("Expected command failure, got \(error)")
                }
                XCTAssertEqual(arguments.contains("--session"), session)
                XCTAssertEqual(exitCode, -1)
                XCTAssertTrue(output.contains("Timed out while running harn"))
                XCTAssertTrue(output.contains("partial-view-diagnostic"))
            }
        }
    }

    func testDefaultRunnerDrainsDiagnosticsAndSurfacesCommandFailure() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("harn")
        try """
        #!/bin/sh
        test "$1" = runs && test "$2" = view && test "$4" = --json || exit 8
        head -c 262144 /dev/zero >&2
        printf '{"schema":"harn.run_view.v1","schema_version":1,"run":{"run_id":"real-child"}}'
        if test "$3" = fail; then printf final-diagnostic >&2; exit 9; fi
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let loader = HarnRunSessionViewLoader(binaryResolver: { _ in script.path })
        let view = try loader.runView(path: "success", projectRoot: directory.path, timeoutSeconds: 2)
        XCTAssertEqual(view.run.runId, "real-child")
        XCTAssertThrowsError(try loader.runView(path: "fail", projectRoot: directory.path, timeoutSeconds: 2)) { error in
            guard case let .commandFailed(arguments, exitCode, output) = error as? HarnRunSessionViewLoaderError else {
                return XCTFail("Expected command failure, got \(error)")
            }
            XCTAssertEqual(arguments, ["runs", "view", "fail", "--json"])
            XCTAssertEqual(exitCode, 9)
            XCTAssertTrue(output.contains("final-diagnostic"))
        }
    }

    func testRunViewAcceptsNullOptionalFieldsEmittedByHarn() throws {
        let view = try decodeRunView([
            "schema": "harn.run_view.v1",
            "schema_version": 1,
            "run": [
                "run_id": "hxe-nullable",
                "workflow_id": "harn.execution",
                "workflow_name": NSNull(),
                "finished_at": NSNull(),
                "duration_ms": NSNull()
            ],
            "visible_text": NSNull(),
            "transcript": ["summary": NSNull()],
            "stages": [[
                "id": "stage-nullable",
                "finished_at": NSNull(),
                "duration_ms": NSNull(),
                "visible_text": NSNull()
            ]]
        ])

        XCTAssertEqual(view.run.runId, "hxe-nullable")
        XCTAssertNil(view.run.workflowName)
        XCTAssertNil(view.visibleText)
        XCTAssertNil(view.transcript.summary)
        XCTAssertNil(view.stages.first?.visibleText)
    }

    func testRunViewDecodesPublicProjection() throws {
        let view = try decodeRunView([
            "schema": "harn.run_view.v1",
            "schema_version": 1,
            "producer": [
                "name": "harn",
                "version": "0.8.116"
            ],
            "run": [
                "run_id": "run-1",
                "session_id": "session-1",
                "run_path": "/tmp/run.json",
                "status": "completed",
                "workflow_id": "agent",
                "workflow_name": "Agent",
                "task": "Fix the parser",
                "child_runs": [
                    [
                        "worker_id": "worker-a",
                        "worker_name": "Worker A",
                        "run_id": "child-1",
                        "run_path": ".harn-runs/child.json",
                        "status": "completed",
                        "task": "Add coverage"
                    ]
                ]
            ],
            "projection": [
                "projection_id": "projection-1",
                "projection_hash": "sha256:projection",
                "prefix_hash": "sha256:prefix",
                "last_event_id": 42
            ],
            "visible_text": "Done.",
            "transcript": [
                "present": true,
                "message_count": 2,
                "event_count": 3,
                "summary": "Parser fixed"
            ],
            "usage": [
                "input_tokens": 10,
                "output_tokens": 5,
                "total_duration_ms": 123,
                "call_count": 1,
                "total_cost": 0.001,
                "models": ["test-model"]
            ],
            "artifacts": [
                [
                    "id": "artifact-1",
                    "kind": "test_result",
                    "title": "Unit tests",
                    "preview": "Passed"
                ]
            ],
            "metadata": [
                "artifact_count": 1,
                "child_run_count": 1
            ]
        ])

        XCTAssertEqual(view.schema, harnRunViewV1Schema)
        XCTAssertEqual(view.producer.version, "0.8.116")
        XCTAssertEqual(view.run.sessionId, "session-1")
        XCTAssertEqual(view.run.childRuns.first?.workerId, "worker-a")
        XCTAssertEqual(view.projection.lastEventId, 42)
        XCTAssertEqual(view.usage.inputTokens, 10)
        XCTAssertEqual(view.usage.totalCost, 0.001)
        XCTAssertEqual(view.artifacts.first?.workerArtifact(index: 0).title, "Unit tests")
        XCTAssertEqual(view.metadata.childRunCount, 1)
        XCTAssertEqual(view.evidence, HarnExecutionEvidenceRecord())
    }

    func testRunViewDecodesCompleteExecutionEvidence() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/harn-run-view-v1-root-transcript.json")
        let view = try JSONDecoder().decode(HarnRunView.self, from: Data(contentsOf: fixture))

        XCTAssertEqual(view.evidence.executionId, "hxe-019c13e0-8080-7000-8000-000000000001")
        XCTAssertEqual(view.evidence.traceSpans.map(\.spanId), [2, 1])
        let span = try XCTUnwrap(view.evidence.traceSpans.first)
        XCTAssertEqual(span.parentSpanId, 1)
        XCTAssertEqual(span.ttftMs, 375)
        XCTAssertEqual(span.metadata["harn.execution.id"], view.evidence.executionId.map(HarnACPValue.string))
        XCTAssertEqual(view.evidence.flightRecording?.retainedEvents, 64)
        XCTAssertEqual(view.evidence.flightRecording?.path, nil)
        XCTAssertEqual(view.evidence.gaps.first?.code, "export_failed")
    }

    func testRunViewRejectsUnexpectedSchema() throws {
        let data = try jsonData([
            "schema": "harn.run_record.internal",
            "schema_version": 1
        ])

        XCTAssertThrowsError(try HarnRunView.decodeV1(data)) { error in
            XCTAssertEqual(
                error as? HarnViewDecodeError,
                .unsupportedSchema(
                    expected: harnRunViewV1Schema,
                    actual: "harn.run_record.internal",
                    version: 1
                )
            )
        }
    }

    func testSessionViewRejectsUnexpectedVersion() throws {
        let data = try jsonData([
            "schema": "harn.session_view.v1",
            "schema_version": 2
        ])

        XCTAssertThrowsError(try HarnSessionView.decodeV1(data)) { error in
            XCTAssertEqual(
                error as? HarnViewDecodeError,
                .unsupportedSchema(expected: harnSessionViewV1Schema, actual: "harn.session_view.v1", version: 2)
            )
        }
    }

    func testLoaderRunsHarnRunViewCommand() throws {
        let recorder = CommandRecorder(stdout: try jsonString([
            "schema": "harn.run_view.v1",
            "schema_version": 1,
            "run": ["run_id": "run-1"]
        ]))
        let loader = HarnRunSessionViewLoader(
            binaryResolver: { _ in "/usr/local/bin/harn" },
            commandRunner: recorder.run
        )

        let view = try loader.runView(path: "/tmp/run.json", projectRoot: "/tmp/project", timeoutSeconds: 7)

        XCTAssertEqual(view.run.runId, "run-1")
        XCTAssertEqual(recorder.binaryPath, "/usr/local/bin/harn")
        XCTAssertEqual(recorder.arguments, ["runs", "view", "/tmp/run.json", "--json"])
        XCTAssertEqual(recorder.projectRoot, "/tmp/project")
        XCTAssertEqual(recorder.timeoutSeconds, 7)
    }

    func testLoaderRunsHarnSessionViewCommand() throws {
        let recorder = CommandRecorder(stdout: try jsonString([
            "schema": "harn.session_view.v1",
            "schema_version": 1,
            "session": [
                "session_id": "session-1",
                "run_count": 1
            ]
        ]))
        let loader = HarnRunSessionViewLoader(
            binaryResolver: { _ in "/usr/local/bin/harn" },
            commandRunner: recorder.run
        )

        let view = try loader.sessionView(path: "/tmp/run.json", projectRoot: "/tmp/project")

        XCTAssertEqual(view.session.sessionId, "session-1")
        XCTAssertEqual(recorder.arguments, ["runs", "view", "/tmp/run.json", "--session", "--json"])
    }

    private func decodeRunView(_ object: [String: Any]) throws -> HarnRunView {
        try HarnRunView.decodeV1(jsonData(object))
    }

    private func jsonString(_ object: [String: Any]) throws -> String {
        let data = try jsonData(object)
        return try XCTUnwrap(String(data: data, encoding: .utf8))
    }

    private func jsonData(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
}

private final class CommandRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let stdoutValue: String
    private(set) var binaryPath: String?
    private(set) var arguments: [String] = []
    private(set) var projectRoot: String?
    private(set) var timeoutSeconds: TimeInterval?

    init(stdout: String) {
        stdoutValue = stdout
    }

    func run(
        binaryPath: String,
        arguments: [String],
        projectRoot: String,
        environment: [String: String],
        timeoutSeconds: TimeInterval
    ) -> HarnRunSessionViewProcessResult {
        _ = environment
        lock.lock()
        self.binaryPath = binaryPath
        self.arguments = arguments
        self.projectRoot = projectRoot
        self.timeoutSeconds = timeoutSeconds
        lock.unlock()
        return HarnRunSessionViewProcessResult(stdout: stdoutValue, stderr: "", exitCode: 0)
    }
}
