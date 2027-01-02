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

    private static let activeRuns = ".harn/active-runs"

    private static func activeRunsDirectory(projectRoot: String) -> String {
        HarnVMBridge.runtimePaths(projectRoot: projectRoot)?.activeRunsRoot
            ?? (projectRoot as NSString).appendingPathComponent(activeRuns)
    }

    /// The names of Burin's own markers there. Anything else is not Burin's to
    /// count or to delete.
    private static func tokens(projectRoot: String) -> [String] {
        guard ProjectHousekeeping.link(on: activeRuns, in: projectRoot) == nil else { return [] }
        let dir = activeRunsDirectory(projectRoot: projectRoot)
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter(isToken)
    }

    private static func isToken(_ name: String) -> Bool {
        UUID(uuidString: name)?.uuidString.lowercased() == name
    }

    public static func beginRun(projectRoot: String) -> String? {
        let token = UUID().uuidString.lowercased()
        let payload = """
        pid=\(ProcessInfo.processInfo.processIdentifier)
        started_at=\(Date().timeIntervalSince1970)
        """
        do {
            try ProjectHousekeeping.write(Data(payload.utf8), to: "\(activeRuns)/\(token)", in: projectRoot)
        } catch {
            return nil
        }
        return token
    }

    public static func endRun(projectRoot: String, token: String?) {
        guard let token, isToken(token) else { return }
        try? ProjectHousekeeping.removeFile("\(activeRuns)/\(token)", in: projectRoot)
    }

    public static func hasActiveRuns(projectRoot: String) -> Bool {
        pruneStaleTokens(projectRoot: projectRoot)
        return !tokens(projectRoot: projectRoot).isEmpty
    }

    private static func pruneStaleTokens(projectRoot: String) {
        let dir = activeRunsDirectory(projectRoot: projectRoot)
        let now = Date()
        for entry in tokens(projectRoot: projectRoot) {
            let path = (dir as NSString).appendingPathComponent(entry)
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let modifiedAt = attrs[.modificationDate] as? Date else {
                continue
            }
            if now.timeIntervalSince(modifiedAt) > staleTokenAge {
                try? ProjectHousekeeping.removeFile("\(activeRuns)/\(entry)", in: projectRoot)
            }
        }
    }
}
