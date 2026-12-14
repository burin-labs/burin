//
//  SidebarHarnCLIMock.swift
//  BurinAppTests
//
//  Shared mock harn CLI for sidebar-store tests. Models the canned outputs
//  the store reads (version/inspect/dlq/queue/trust) plus per-event replay
//  and discard responses so tests can exercise bulk DLQ flows.
//

import Foundation
@testable import BurinApp

actor SidebarHarnCLIMock {
    struct ReplayCanned {
        let output: String
        let exitCode: Int32
    }

    typealias ReplayBehavior = @Sendable (_ eventID: String) -> ReplayCanned
    typealias DiscardBehavior = @Sendable (_ entryID: String) -> ReplayCanned

    private let versionOutput: String
    private let inspectOutput: String
    private let dlqOutput: String
    private let queueOutput: String
    private let trustOutput: String
    private let defaultReplayOutput: String?
    private let replayBehavior: ReplayBehavior?
    private let discardBehavior: DiscardBehavior?

    init(
        versionOutput: String,
        inspectOutput: String,
        dlqOutput: String,
        queueOutput: String = """
        {
          "dispatcher": { "stranded_envelopes": [] },
          "worker_queues": []
        }
        """,
        trustOutput: String = "[]",
        replayOutput: String? = nil,
        replayBehavior: ReplayBehavior? = nil,
        discardBehavior: DiscardBehavior? = nil
    ) {
        self.versionOutput = versionOutput
        self.inspectOutput = inspectOutput
        self.dlqOutput = dlqOutput
        self.queueOutput = queueOutput
        self.trustOutput = trustOutput
        self.defaultReplayOutput = replayOutput
        self.replayBehavior = replayBehavior
        self.discardBehavior = discardBehavior
    }

    func run(
        binaryPath: String,
        arguments: [String],
        projectRoot: String,
        environment: [String: String]
    ) -> HarnSidebarCommandResult {
        if arguments == ["version"] {
            return HarnSidebarCommandResult(output: versionOutput, exitCode: 0)
        }

        if arguments.first == "run" {
            return HarnSidebarCommandResult(output: trustOutput, exitCode: 0)
        }

        switch arguments.dropFirst().first {
        case "inspect":
            return HarnSidebarCommandResult(output: inspectOutput, exitCode: 0)
        case "queue":
            return HarnSidebarCommandResult(output: queueOutput, exitCode: 0)
        case "dlq":
            return handleDLQ(arguments: arguments)
        case "replay":
            return handleReplay(arguments: arguments)
        default:
            return HarnSidebarCommandResult(output: "unexpected command", exitCode: 1)
        }
    }

    private func handleDLQ(arguments: [String]) -> HarnSidebarCommandResult {
        if let discardIndex = arguments.firstIndex(of: "--discard"),
           discardIndex + 1 < arguments.count {
            let entryID = arguments[discardIndex + 1]
            if let discardBehavior {
                let canned = discardBehavior(entryID)
                return HarnSidebarCommandResult(output: canned.output, exitCode: canned.exitCode)
            }
            return HarnSidebarCommandResult(output: "", exitCode: 0)
        }
        if let replayIndex = arguments.firstIndex(of: "--replay"),
           replayIndex + 1 < arguments.count {
            let entryID = arguments[replayIndex + 1]
            return runReplayBehavior(eventID: entryID)
        }
        return HarnSidebarCommandResult(output: dlqOutput, exitCode: 0)
    }

    private func handleReplay(arguments: [String]) -> HarnSidebarCommandResult {
        // `harn orchestrator replay <event_id> [--flags...]` — the event id is
        // always the third positional, regardless of the flags that follow.
        let eventID = arguments.count >= 3 ? arguments[2] : ""
        return runReplayBehavior(eventID: eventID)
    }

    private func runReplayBehavior(eventID: String) -> HarnSidebarCommandResult {
        if let replayBehavior {
            let canned = replayBehavior(eventID)
            return HarnSidebarCommandResult(output: canned.output, exitCode: canned.exitCode)
        }
        if let defaultReplayOutput {
            return HarnSidebarCommandResult(output: defaultReplayOutput, exitCode: 0)
        }
        return HarnSidebarCommandResult(output: "", exitCode: 0)
    }
}
