import XCTest
@testable import BurinApp

@MainActor
final class HarnTriggerTimelineStreamerTests: XCTestCase {
    func testSubscribePollsAndDecodesSnapshot() async throws {
        let cli = MockTimelineCLI(responses: [Self.fixtureSnapshot])
        let streamer = HarnTriggerTimelineStreamer(
            commandRunner: cli.commandRunner,
            remoteFetcher: { _ in .failure(anyError) },
            pollInterval: 0.05
        )

        let loaded = expectation(description: "snapshot loaded")
        let sink = TimelineStateSink(streamer: streamer) { state in
            if case .loaded(let snapshot, _) = state, snapshot.runID == "run_1" {
                loaded.fulfill()
            }
        }

        streamer.subscribe(
            eventID: "evt_1",
            binaryPath: "/usr/local/bin/harn",
            scriptPath: "/tmp/trigger-timeline.harn",
            projectRoot: "/tmp/project",
            environment: [:]
        )

        await fulfillment(of: [loaded], timeout: 2.0)
        sink.cancel()
        let invocations = await cli.invocations
        XCTAssertGreaterThanOrEqual(invocations.count, 1)
        XCTAssertTrue(invocations.first?.contains("--event-id") == true)
    }

    func testTerminalStatusStopsPolling() async throws {
        let cli = MockTimelineCLI(responses: [Self.fixtureSnapshot])
        let streamer = HarnTriggerTimelineStreamer(
            commandRunner: cli.commandRunner,
            remoteFetcher: { _ in .failure(anyError) },
            pollInterval: 0.05
        )

        let stream = try XCTUnwrap(streamer.subscribe(
            eventID: "evt_1",
            binaryPath: "/usr/local/bin/harn",
            scriptPath: "/tmp/trigger-timeline.harn",
            projectRoot: "/tmp/project",
            environment: [:]
        ))
        await stream.value

        let invocations = await cli.invocations.count
        XCTAssertEqual(invocations, 1, "polling must stop once the run reports a terminal status")
    }

    func testFetchesRemoteSegmentsForA2AHop() async throws {
        let cli = MockTimelineCLI(responses: [Self.fixtureSnapshot])
        let remoteSnapshot = TriggerTimelineSnapshot(
            traceID: "remote_trace",
            runID: "remote_run",
            workflowID: "remote_workflow",
            status: "succeeded",
            lastUpdatedAtMs: 0,
            nodes: [],
            edges: [],
            remotePointers: []
        )
        let streamer = HarnTriggerTimelineStreamer(
            commandRunner: cli.commandRunner,
            remoteFetcher: { _ in .success(remoteSnapshot) },
            pollInterval: 0.05
        )

        let remoteLoaded = expectation(description: "remote segment loaded")
        let sink = TimelineRemoteSink(streamer: streamer) { segments in
            if case .loaded(let snapshot)? = segments["a2a:1:https://example/graph/abc"],
               snapshot.runID == "remote_run" {
                remoteLoaded.fulfill()
            }
        }

        streamer.subscribe(
            eventID: "evt_1",
            binaryPath: "/usr/local/bin/harn",
            scriptPath: "/tmp/trigger-timeline.harn",
            projectRoot: "/tmp/project",
            environment: [:]
        )

        await fulfillment(of: [remoteLoaded], timeout: 2.0)
        sink.cancel()
    }

    func testFailedExitSurfacesAsFailedState() async throws {
        let cli = MockTimelineCLI(responses: [], exitCode: 7, errorOutput: "boom")
        let streamer = HarnTriggerTimelineStreamer(
            commandRunner: cli.commandRunner,
            remoteFetcher: { _ in .failure(anyError) },
            pollInterval: 0.05
        )

        let failed = expectation(description: "failed state reached")
        let sink = TimelineStateSink(streamer: streamer) { state in
            if case .failed(let message) = state, message.contains("boom") {
                failed.fulfill()
            }
        }

        streamer.subscribe(
            eventID: "evt_1",
            binaryPath: "/usr/local/bin/harn",
            scriptPath: "/tmp/trigger-timeline.harn",
            projectRoot: "/tmp/project",
            environment: [:]
        )

        await fulfillment(of: [failed], timeout: 2.0)
        sink.cancel()
    }

    private static let fixtureSnapshot = """
    {
      "trace_id": "trace_abc",
      "run_id": "run_1",
      "workflow_id": "summarize_workflow",
      "status": "failed",
      "last_updated_at_ms": 1730000002500,
      "nodes": [
        {
          "id": "trigger:1", "label": "github:issue.opened", "kind": "trigger",
          "status": "received", "outcome": "verified",
          "trace_id": "trace_abc", "run_id": "run_1",
          "occurred_at_ms": 1730000000000, "metadata": {}
        },
        {
          "id": "a2a:1", "label": "remote-agent.classify", "kind": "a2a_hop",
          "status": "running", "outcome": "in_flight",
          "trace_id": "trace_abc", "run_id": "run_1",
          "occurred_at_ms": 1730000001500,
          "metadata": {
            "a2a.agent": "classifier@example",
            "a2a.run_graph_ptr": "https://example/graph/abc"
          }
        }
      ],
      "edges": [
        { "from_id": "trigger:1", "to_id": "a2a:1", "kind": "a2a_dispatch" }
      ],
      "remote_pointers": [
        {
          "node_id": "a2a:1",
          "run_graph_ptr": "https://example/graph/abc",
          "agent": "classifier@example"
        }
      ]
    }
    """
}

private let anyError = NSError(domain: "test", code: -1, userInfo: nil)

private actor MockTimelineCLI {
    nonisolated var commandRunner: HarnTriggerTimelineStreamer.CommandRunner {
        { [self] binary, arguments, root, env in
            await run(binaryPath: binary, arguments: arguments, projectRoot: root, environment: env)
        }
    }

    private let responses: [String]
    private let exitCode: Int32
    private let errorOutput: String
    private(set) var invocations: [[String]] = []
    private var cursor: Int = 0

    init(responses: [String], exitCode: Int32 = 0, errorOutput: String = "") {
        self.responses = responses
        self.exitCode = exitCode
        self.errorOutput = errorOutput
    }

    func run(
        binaryPath: String,
        arguments: [String],
        projectRoot: String,
        environment: [String: String]
    ) async -> HarnSidebarCommandResult {
        invocations.append(arguments)
        if exitCode != 0 {
            return HarnSidebarCommandResult(output: errorOutput, exitCode: exitCode)
        }
        if responses.isEmpty {
            return HarnSidebarCommandResult(output: "{}", exitCode: 0)
        }
        let response = responses[min(cursor, responses.count - 1)]
        cursor += 1
        return HarnSidebarCommandResult(output: response, exitCode: 0)
    }
}

@MainActor
private final class TimelineStateSink {
    private var task: Task<Void, Never>?

    init(
        streamer: HarnTriggerTimelineStreamer,
        onState: @escaping @MainActor (TriggerTimelineLoadState) -> Void
    ) {
        self.task = Task { [weak streamer] in
            guard let streamer else { return }
            for await state in streamer.$state.values {
                onState(state)
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}

@MainActor
private final class TimelineRemoteSink {
    private var task: Task<Void, Never>?

    init(
        streamer: HarnTriggerTimelineStreamer,
        onSegments: @escaping @MainActor ([String: RemoteTimelineFetchStatus]) -> Void
    ) {
        self.task = Task { [weak streamer] in
            guard let streamer else { return }
            for await segments in streamer.$remoteSegments.values {
                onSegments(segments)
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}
