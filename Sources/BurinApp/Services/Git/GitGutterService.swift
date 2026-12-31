//
//  GitGutterService.swift
//  burin
//
//  Computes line-level git diff status (added/modified/deleted) for a file
//  by comparing current content against the git HEAD version.
//

import Foundation
import BurinCore

enum GitLineStatus {
    case added
    case modified
    case deleted  // Marks the line *after* which lines were deleted
}

struct GitGutterInfo {
    /// Map of 1-based line number to status
    let lineStatus: [Int: GitLineStatus]

    static let empty = GitGutterInfo(lineStatus: [:])
}

@MainActor
class GitGutterService: ObservableObject {
    static let shared = GitGutterService()

    @Published var gutterInfo: [String: GitGutterInfo] = [:]  // filePath → info

    private var debounceTimers: [String: Timer] = [:]
    private var headVersions: [String: HeadVersion] = [:]

    /// A file's committed text. `commit` is nil when only Git itself could read
    /// HEAD, and such a version is never reused.
    private struct HeadVersion: Sendable {
        let commit: String?
        let text: String
    }

    func updateGutter(forFile path: String, currentContent: String) {
        debounceTimers[path]?.invalidate()
        debounceTimers[path] = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
            Task { @MainActor in
                await self?.computeGutter(forFile: path, currentContent: currentContent)
            }
        }
    }

    func clearGutter(forFile path: String) {
        gutterInfo.removeValue(forKey: path)
        headVersions.removeValue(forKey: path)
        debounceTimers[path]?.invalidate()
        debounceTimers.removeValue(forKey: path)
    }

    func computeGutter(forFile path: String, currentContent: String) async {
        // Run EVERYTHING off the main actor to avoid blocking UI
        let known = headVersions[path]
        let (result, head) = await Task.detached(priority: .userInitiated) { () -> (GitGutterInfo, HeadVersion?) in
            guard let head = Self.headVersion(forFile: path, known: known) else {
                return (.empty, nil)
            }
            let oldLines = head.text.components(separatedBy: "\n")
            let newLines = currentContent.components(separatedBy: "\n")
            return (Self.computeLineDiff(old: oldLines, new: newLines), head)
        }.value
        headVersions[path] = head
        gutterInfo[path] = result
    }

    /// Returns `known` while HEAD still names its commit, and asks Git otherwise.
    /// Blocks, so it must only be called from a background thread.
    private nonisolated static func headVersion(forFile path: String, known: HeadVersion?) -> HeadVersion? {
        var dir = (path as NSString).deletingLastPathComponent
        var gitRoot: String?
        while dir != "/" {
            if FileManager.default.fileExists(atPath: (dir as NSString).appendingPathComponent(".git")) {
                gitRoot = dir
                break
            }
            dir = (dir as NSString).deletingLastPathComponent
        }

        guard let root = gitRoot else { return nil }
        let commit = headCommit(repositoryRoot: root)
        if let known, let commit, known.commit == commit { return known }

        let relativePath = String(path.dropFirst(root.count + 1))
        // Naming the commit, not HEAD, keeps the text and its key together when
        // HEAD moves between the two reads.
        guard let launch = ProjectGit.launch(
            ["show", "\(commit ?? "HEAD"):\(relativePath)"],
            at: root, trusted: WorkspaceTrustStore.shared.allowsProjectPrograms(in: root)
        ), let result = try? SubprocessDrain.run(
            executable: launch.executable,
            arguments: launch.arguments,
            currentDirectory: root,
            environment: launch.environment,
            timeout: 20,
            outputMode: .discardStderr
        ), result.exitCode == 0,
        let text = String(data: result.stdoutData, encoding: .utf8) else { return nil }
        return HeadVersion(commit: commit, text: text)
    }

    /// The commit HEAD names, read from the repository's files. Nil for any
    /// layout this does not recognize, such as reftable storage.
    private nonisolated static func headCommit(repositoryRoot: String) -> String? {
        func read(_ url: URL) -> String? {
            (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .newlines)
        }
        func objectID(_ text: some StringProtocol) -> String? {
            [40, 64].contains(text.utf8.count) && text.allSatisfy(\.isHexDigit) ? String(text) : nil
        }

        let root = URL(fileURLWithPath: repositoryRoot, isDirectory: true)
        var gitDirectory = root.appendingPathComponent(".git", isDirectory: true)
        // Linked worktrees and submodules have a `.git` file naming the real directory.
        if let pointer = read(root.appendingPathComponent(".git")), pointer.hasPrefix("gitdir: ") {
            gitDirectory = URL(fileURLWithPath: String(pointer.dropFirst(8)), isDirectory: true, relativeTo: root)
        }
        guard let head = read(gitDirectory.appendingPathComponent("HEAD")) else { return nil }
        guard head.hasPrefix("ref: refs/heads/") else { return objectID(head) }

        // Branches live in the repository a linked worktree shares.
        let branch = String(head.dropFirst(5))
        let sharedDirectory = read(gitDirectory.appendingPathComponent("commondir")).map {
            URL(fileURLWithPath: $0, isDirectory: true, relativeTo: gitDirectory)
        } ?? gitDirectory
        if let loose = read(sharedDirectory.appendingPathComponent(branch)) { return objectID(loose) }
        let packed = read(sharedDirectory.appendingPathComponent("packed-refs"))
        return packed?.split(separator: "\n").first { $0.hasSuffix(" \(branch)") }
            .flatMap { line in objectID(line.prefix { $0 != " " }) }
    }

    /// Pair deleted and inserted lines within each change block as modifications.
    /// Matching is shared with edit previews; only gutter presentation lives here.
    nonisolated static func computeLineDiff(old: [String], new: [String]) -> GitGutterInfo {
        var result: [Int: GitLineStatus] = [:]
        var line = 1
        var deletions = 0
        var insertions = 0
        func finishChange() {
            for offset in 0..<insertions {
                result[line + offset] = offset < deletions ? .modified : .added
            }
            line += insertions
            if deletions > insertions {
                result[line] = .deleted
            }
            deletions = 0
            insertions = 0
        }
        for operation in DiffEngine.editScript(old: old, new: new) {
            switch operation {
            case .delete: deletions += 1
            case .insert: insertions += 1
            case .equal:
                finishChange()
                line += 1
            }
        }
        finishChange()
        return GitGutterInfo(lineStatus: result)
    }
}
