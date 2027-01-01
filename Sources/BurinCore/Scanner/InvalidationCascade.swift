//
//  InvalidationCascade.swift
//  BurinCore
//
//  Single entry point for cascading invalidation when a file changes.
//  Generated context digests are rebuilt from current project state by the
//  enrichment pipeline; ordinary edits remove stale digest files instead of
//  leaving sentinel state that prompt assembly has to interpret.
//  Called by CoreToolExecutor after writes and by the daemon on fileChanged RPC.
//

import Foundation

public enum InvalidationCascade {

    /// Invalidate caches for a file change. The next refresh pass picks the
    /// updated content up via the Harn scanner; this entry point is just the
    /// fan-out signal so MetadataStorage and observers know to drop their
    /// memoized state.
    public static func invalidateCaches(
        path: String,
        projectRoot: String
    ) {
        MetadataStorage.shared.invalidateCache(for: projectRoot)
        guard !isContextDigestPath(path, projectRoot: projectRoot) else {
            return
        }
        removeGeneratedContextDigests(projectRoot: projectRoot)
    }

    private static func removeGeneratedContextDigests(projectRoot: String) {
        guard ProjectHousekeeping.link(on: ".burin/context-digests", in: projectRoot) == nil else { return }
        let digestsDir = (projectRoot as NSString).appendingPathComponent(".burin/context-digests")
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: digestsDir) else {
            return
        }
        for entry in entries where entry.hasSuffix(".md") || entry == ContextDigestManifest.fileName {
            try? ProjectHousekeeping.removeFile(".burin/context-digests/\(entry)", in: projectRoot)
        }
    }

    private static func isContextDigestPath(_ path: String, projectRoot: String) -> Bool {
        let rawAbsolute = path.hasPrefix("/") ? path : (projectRoot as NSString).appendingPathComponent(path)
        let absolute = (rawAbsolute as NSString).standardizingPath
        let rawDigestsDir = (projectRoot as NSString).appendingPathComponent(".burin/context-digests")
        let digestsDir = (rawDigestsDir as NSString).standardizingPath
        return absolute == digestsDir || absolute.hasPrefix(digestsDir + "/")
    }
}
