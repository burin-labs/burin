//
//  GitGutterService.swift
//  burin
//
//  Computes line-level git diff status (added/modified/deleted) for a file
//  by comparing current content against the git HEAD version.
//

import Foundation
import LSPClient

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
        debounceTimers[path]?.invalidate()
        debounceTimers.removeValue(forKey: path)
    }

    func computeGutter(forFile path: String, currentContent: String) async {
        // Run EVERYTHING off the main actor to avoid blocking UI
        let result = await Task.detached(priority: .userInitiated) {
            guard let gitContent = Self.getGitHeadContentSync(forFile: path) else {
                return GitGutterInfo.empty
            }
            let oldLines = gitContent.components(separatedBy: "\n")
            let newLines = currentContent.components(separatedBy: "\n")
            return Self.computeLineDiff(old: oldLines, new: newLines)
        }.value
        gutterInfo[path] = result
    }

    /// Synchronous git content retrieval — must ONLY be called from a background thread
    private nonisolated static func getGitHeadContentSync(forFile path: String) -> String? {
        var dir = (path as NSString).deletingLastPathComponent
        var gitRoot: String?
        while dir != "/" {
            if FileManager.default.fileExists(atPath: (dir as NSString).appendingPathComponent(".git")) {
                gitRoot = dir
                break
            }
            dir = (dir as NSString).deletingLastPathComponent
        }

        guard let root = gitRoot, let executable = WorkspaceGit.executable() else { return nil }
        let relativePath = String(path.dropFirst(root.count + 1))

        let process = Process()
        process.executableURL = executable
        process.arguments = ["show", "HEAD:\(relativePath)"]
        process.currentDirectoryURL = URL(fileURLWithPath: root)

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()

        do {
            try ChildProcessLaunch.launch(process)
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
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
