//
//  ProjectForegroundActivity.swift
//  BurinCore
//
//  Project-scoped foreground-agent activity markers shared across processes.
//  Coordinators use these markers to defer expensive background librarian work
//  while any agent run is actively editing or verifying.
//

import Foundation

public enum ProjectForegroundActivity {
    private static let staleTokenAge: TimeInterval = 6 * 60 * 60

    private static func activeRunsDirectory(projectRoot: String) -> String {
        HarnVMBridge.runtimePaths(projectRoot: projectRoot)?.activeRunsRoot
            ?? (projectRoot as NSString).appendingPathComponent(".harn/active-runs")
    }

    public static func beginRun(projectRoot: String) -> String? {
        let dir = activeRunsDirectory(projectRoot: projectRoot)
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        } catch {
            return nil
        }

        let token = UUID().uuidString.lowercased()
        let path = (dir as NSString).appendingPathComponent(token)
        let payload = """
        pid=\(ProcessInfo.processInfo.processIdentifier)
        started_at=\(Date().timeIntervalSince1970)
        """
        let data = payload.data(using: .utf8)
        guard FileManager.default.createFile(atPath: path, contents: data) else {
            return nil
        }
        return token
    }

    public static func endRun(projectRoot: String, token: String?) {
        guard let token, !token.isEmpty else { return }
        let path = (activeRunsDirectory(projectRoot: projectRoot) as NSString).appendingPathComponent(token)
        try? FileManager.default.removeItem(atPath: path)
    }

    public static func hasActiveRuns(projectRoot: String) -> Bool {
        pruneStaleTokens(projectRoot: projectRoot)
        let dir = activeRunsDirectory(projectRoot: projectRoot)
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir) else {
            return false
        }
        return entries.contains { !$0.hasPrefix(".") }
    }

    private static func pruneStaleTokens(projectRoot: String) {
        let dir = activeRunsDirectory(projectRoot: projectRoot)
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir) else {
            return
        }

        let now = Date()
        for entry in entries where !entry.hasPrefix(".") {
            let path = (dir as NSString).appendingPathComponent(entry)
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let modifiedAt = attrs[.modificationDate] as? Date else {
                continue
            }
            if now.timeIntervalSince(modifiedAt) > staleTokenAge {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
    }
}
