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
    /// Resolve a command to its full path by checking common locations and falling
    /// back to `which`. This is intentionally **not** `@MainActor` so it can run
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

        // 2. Check common Homebrew/system paths + Cargo bin
        let commonPaths = [
            "/opt/homebrew/bin/\(command)",
            "/usr/local/bin/\(command)",
            "/usr/bin/\(command)",
            "\(NSHomeDirectory())/.cargo/bin/\(command)"
        ]
        for path in commonPaths where fm.isExecutableFile(atPath: path) {
            return path
        }

        // 3. Fall back to `which`
        guard let result = try? SubprocessDrain.run(
            executable: "/usr/bin/which",
            arguments: [command],
            currentDirectory: nil,
            environment: nil,
            timeout: nil,
            outputMode: .discardStderr
        ), result.exitCode == 0 else {
            return nil
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }
}
