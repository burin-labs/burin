//
//  ProjectArtifactStore.swift
//  burin
//
//  Shared helpers for the per-project `.burin/` artifact files that quality
//  signals (corrections, review decisions) append to. Centralizes project-root
//  resolution and append-only JSONL writes so each signal store stays a thin
//  schema definition rather than re-implementing filesystem plumbing.
//

import Foundation
import BurinCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private let projectArtifactLog = BurinLogger(subsystem: "com.burin.code", category: "ProjectArtifactStore")

public enum ProjectArtifactStore {
    /// Walk up from a file path to the enclosing project root, identified by a
    /// `.burin` or `.git` marker. Returns nil when neither is found.
    ///
    /// A marker is only honored on a directory that is NOT shared scratch space.
    /// Burin's own host-capability IPC staging can leave a `.burin` scratch
    /// marker at a temp root (see #4378/#4379); an unbounded walk would latch
    /// onto it and append product artifacts (review decisions, corrections) into
    /// a shared `.burin` that is scratch, never a user project. Two guards keep
    /// the walk off scratch, both fully portable with no hardcoded paths:
    ///   - it stops at `FileManager.temporaryDirectory` (matching
    ///     `BurinFileOpenResolver`'s #4378 fix), and
    ///   - it rejects any marker-bearing candidate whose directory is
    ///     world-writable + sticky (`+t`) — the defining mode of `/tmp`,
    ///     `/private/tmp`, `/var/tmp`, `/dev/shm` — which the boundary alone
    ///     misses when a literal `/tmp` path is resolved while `$TMPDIR` points
    ///     elsewhere. A `.burin`/`.git` marker on a normal directory (including
    ///     a real project nested below the temp dir) is still honored.
    static func resolveProjectRoot(
        forFile filePath: String,
        fileManager: FileManager = .default,
        boundaryDirectory: URL? = nil
    ) -> String? {
        let stopPath = canonicalPath((boundaryDirectory ?? fileManager.temporaryDirectory).path)
        var currentURL = URL(fileURLWithPath: filePath).deletingLastPathComponent()
        while currentURL.path != "/" {
            // Compare canonically so the macOS `/tmp` -> `/private/tmp` (and
            // `/var` -> `/private/var`) symlink divergence cannot let the walk
            // step past the boundary undetected.
            if canonicalPath(currentURL.path) == stopPath {
                return nil
            }
            let hasMarker = fileManager.fileExists(atPath: currentURL.appendingPathComponent(".burin").path)
                || fileManager.fileExists(atPath: currentURL.appendingPathComponent(".git").path)
            // A marker on shared scratch is never a project root — skip it and
            // keep walking (a real project marker strictly above still resolves).
            if hasMarker && !isSharedScratchDirectory(currentURL.path) {
                return currentURL.path
            }
            currentURL.deleteLastPathComponent()
        }
        return nil
    }

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    /// True when `path` is a directory the OS marks as shared scratch: sticky
    /// (`S_ISVTX`) AND world-writable (`S_IWOTH`). This is the mode of every
    /// Unix shared temp dir (`/tmp`, `/private/tmp`, `/var/tmp`, `/dev/shm`) and
    /// is checked semantically via `stat(2)` so no path is hardcoded.
    private static func isSharedScratchDirectory(_ path: String) -> Bool {
        var status = stat()
        guard stat(path, &status) == 0 else { return false }
        let sticky = (status.st_mode & mode_t(S_ISVTX)) != 0
        let worldWritable = (status.st_mode & mode_t(S_IWOTH)) != 0
        return sticky && worldWritable
    }

    /// `filePath` made relative to `projectRoot`, or the original when it is
    /// not contained within the root.
    static func relativePath(_ filePath: String, projectRoot: String) -> String {
        guard filePath.hasPrefix(projectRoot + "/") else { return filePath }
        return String(filePath.dropFirst(projectRoot.count + 1))
    }

    /// Append a single JSONL record line to `<projectRoot>/.burin/<fileName>`,
    /// creating the directory and file on first write. Returns false on any I/O
    /// failure (logged, never throws).
    @discardableResult
    static func appendJSONLine(_ line: String, fileName: String, projectRoot: String) -> Bool {
        let directory = BurinGitignoreManager.projectBurinDirectoryURL(projectRoot: projectRoot)
        do {
            try BurinGitignoreManager.ensureProjectBurinDirectory(projectRoot: projectRoot)
        } catch {
            projectArtifactLog.error("Failed to create artifact directory (code \((error as NSError).code))")
            return false
        }
        return appendLine(line, to: directory.appendingPathComponent(fileName))
    }

    @discardableResult
    private static func appendLine(_ line: String, to url: URL) -> Bool {
        let text = line + "\n"
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                let handle = try FileHandle(forWritingTo: url)
                defer {
                    do {
                        try handle.close()
                    } catch {
                        projectArtifactLog.error("Failed to close artifact handle (code \((error as NSError).code))")
                    }
                }
                _ = try handle.seekToEnd()
                try handle.write(contentsOf: Data(text.utf8))
                return true
            } catch {
                projectArtifactLog.error("Failed to append artifact record (code \((error as NSError).code))")
                return false
            }
        }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            return true
        } catch {
            projectArtifactLog.error("Failed to write initial artifact record (code \((error as NSError).code))")
            return false
        }
    }
}
