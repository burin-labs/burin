//
//  HarnDebugAdapterLocator.swift
//  burin
//
//  Resolves the path to the harn-dap binary. Consulted by both
//  DebugManager (for the play button / editor toolbar) and DebugLaunchView
//  (for explicit launch configs) so they never disagree on what gets spawned.
//

import Foundation
import BurinCore

enum HarnDebugAdapterLocator {

    /// Search order mirrors HarnVMBridge.findHarnBinary so harn / harn-dap /
    /// harn-lsp all resolve to the same install cohort.
    static func locate() -> String? {
        if let override = ProcessInfo.processInfo.environment["BURIN_HARN_DAP_BINARY"],
           !override.isEmpty,
           FileManager.default.isExecutableFile(atPath: override) {
            return override
        }

        if let bundled = HarnVMBridge.findBundledBinary(named: "harn-dap") {
            return bundled
        }

        let home = NSHomeDirectory()
        let candidates = [
            "\(home)/.cargo/bin/harn-dap",
            "/opt/homebrew/bin/harn-dap",
            "/usr/local/bin/harn-dap"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
