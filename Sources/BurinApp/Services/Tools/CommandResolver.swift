//
//  CommandResolver.swift
//  burin
//
//  Static helper that resolves command paths without blocking the main actor.
//  Used by FormatterService to avoid deadlocks when the settings UI triggers
//  cachedResolvedCommand while the main thread is already holding a lock.
//

import Foundation
import LSPClient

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
        let process = Process()
        let pipe = Pipe()

        process.executableURL = URL(fileURLWithPath: "/usr/bin/which")
        process.arguments = [command]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try ChildProcessLaunch.launch(process)
            process.waitUntilExit()
        } catch {
            return nil
        }

        guard process.terminationStatus == 0 else {
            return nil
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let path = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let resolvedPath = path, !resolvedPath.isEmpty else {
            return nil
        }

        return resolvedPath
    }
}
