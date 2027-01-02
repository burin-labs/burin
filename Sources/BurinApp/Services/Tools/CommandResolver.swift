//
//  CommandResolver.swift
//  burin
//
//  Static helper that resolves command paths without blocking the main actor.
//  Used by FormatterService to avoid deadlocks when the settings UI triggers
//  cachedResolvedCommand while the main thread is already holding a lock.
//

import Foundation
import BurinCore

enum CommandResolver {
    /// Resolve a command to its full path in the project, then on the
    /// search path. This is intentionally **not** `@MainActor` so it can run
    /// on a background thread without blocking the UI.
    static func resolve(_ command: String, projectRoot: String? = nil) -> String? {
        let fm = FileManager.default

        // 1. Check project-local node_modules/.bin
        if let projectRoot = projectRoot {
            let localBin = (projectRoot as NSString).appendingPathComponent("node_modules/.bin/\(command)")
            if fm.isExecutableFile(atPath: localBin) {
                return localBin
            }
        }

        // 2. The search path and the usual tool folders
        return ExecutableResolver.resolve(command)
    }
}
