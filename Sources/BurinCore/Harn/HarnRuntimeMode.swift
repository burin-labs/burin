//
//  HarnRuntimeMode.swift
//  BurinCore
//
//  Selects how the IDE drives the Harn VM for long-running agent loops.
//
//  - `externalServe`: the IDE attaches as a peer to a long-lived
//    `harn serve api` process supervised by `ExternalHarnRuntime`.
//    The runtime survives IDE quit and IDE crash, so a 20+ minute
//    agent loop keeps making progress with the IDE closed.
//
//  - `inProcess`: the legacy path — `HarnVMBridge` spawns
//    `harn serve acp` as a child of the IDE process per run. Useful
//    for fully offline / airgapped use or for debugging the bridge
//    itself. Quitting the IDE terminates any active runs.
//
//  Short-lived pipelines (notebook cells, metadata enrichment) always
//  use the in-process bridge regardless of this setting — they do not
//  need to survive IDE quit and benefit from zero attach latency.
//

import Foundation

public enum HarnRuntimeMode: String, Sendable, CaseIterable, Codable {
    case externalServe = "external_serve"
    case inProcess = "in_process"

    public static var defaultMode: HarnRuntimeMode { .externalServe }
}
