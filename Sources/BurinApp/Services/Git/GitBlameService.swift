//
//  GitBlameService.swift
//  burin
//
//  Service that runs `git blame --porcelain` and parses the output into
//  per-line blame information. Results are cached per file path and
//  invalidated when the file is saved or its content changes.
//

import Foundation

/// Cached commit metadata from porcelain blame output
struct BlameCommitInfo {
    var author: String
    var date: Date
    var summary: String
}

// MARK: - Blame Data Model

struct BlameLine: Equatable {
    let lineNumber: Int       // 1-based
    let commitHash: String
    let author: String
    let date: Date
    let summary: String

    /// Returns a human-readable relative time string.
    var relativeTime: String {
        BlameLine.formatRelativeTime(from: date)
    }

    /// Author name truncated to fit the blame gutter.
    func truncatedAuthor(_ maxChars: Int = 12) -> String {
        if author.count <= maxChars { return author }
        return String(author.prefix(maxChars - 1)) + "…"
    }

    static func formatRelativeTime(from date: Date) -> String {
        let now = Date()
        let seconds = now.timeIntervalSince(date)
        guard seconds > 0 else { return "now" }

        let minutes = Int(seconds / 60)
        let hours = Int(seconds / 3600)
        let days = Int(seconds / 86400)
        let months = Int(seconds / (86400 * 30))
        let years = Int(seconds / (86400 * 365))

        if minutes < 60 {
            return "\(max(1, minutes))m ago"
        } else if hours < 24 {
            return "\(hours)h ago"
        } else if days < 30 {
            return "\(days)d ago"
        } else if months < 12 {
            return "\(months)mo ago"
        } else {
            return "\(years)y ago"
        }
    }
}

// MARK: - Git Blame Service

@MainActor
class GitBlameService: ObservableObject {
    static let shared = GitBlameService()

    @Published var blameData: [String: [BlameLine]] = [:]  // filePath → blame lines

    /// Tracks the content hash at the time blame was fetched, for cache invalidation.
    private var contentHashes: [String: Int] = [:]

    /// Whether a blame fetch is currently in progress for a given file.
    private var inFlight: Set<String> = []

    private init() {}

    // MARK: - Public API

    /// Fetch blame for a file. Returns cached results if the content hasn't changed.
    func fetchBlame(filePath: String, projectRoot: String? = nil, currentContent: String) {
        let contentHash = currentContent.hashValue

        // Return cached if content hasn't changed
        if contentHashes[filePath] == contentHash, blameData[filePath] != nil {
            return
        }

        // Don't start another fetch if one is in-flight for this file
        guard !inFlight.contains(filePath) else { return }
        inFlight.insert(filePath)

        let workDir = projectRoot ?? (filePath as NSString).deletingLastPathComponent

        Task {
            let lines = await blame(filePath: filePath, projectRoot: workDir)
            self.blameData[filePath] = lines
            self.contentHashes[filePath] = contentHash
            self.inFlight.remove(filePath)
        }
    }

    /// Invalidate cached blame for a file (e.g., after save).
    func invalidate(filePath: String) {
        blameData.removeValue(forKey: filePath)
        contentHashes.removeValue(forKey: filePath)
    }

    /// Clear all cached blame data.
    func clearAll() {
        blameData.removeAll()
        contentHashes.removeAll()
    }

    // MARK: - Git Blame Parsing

    /// Run `git blame --porcelain` and parse the output.
    func blame(filePath: String, projectRoot: String) async -> [BlameLine] {
        let output = await runGit(
            ["blame", "--porcelain", filePath],
            at: projectRoot
        )

        guard !output.isEmpty else { return [] }
        return parsePorcelainBlame(output)
    }

    /// Parse git blame --porcelain output format.
    ///
    /// Each block looks like:
    /// ```
    /// <sha> <orig-line> <final-line> [<num-lines>]
    /// author <name>
    /// author-mail <email>
    /// author-time <timestamp>
    /// author-tz <tz>
    /// committer <name>
    /// ...
    /// summary <text>
    /// ...
    /// \t<actual line content>
    /// ```
    ///
    /// When a commit appears again, only the first line (sha + line numbers) is shown
    /// without the metadata fields.
    /// Parse commit metadata lines (author, author-time, summary) starting at index `i`.
    /// Returns the parsed info and the updated line index (pointing past the content line).
    private func parseCommitMetadata(lines: [String], from startIndex: Int) -> (BlameCommitInfo, Int) {
        var author = "Unknown"
        var timestamp: TimeInterval = 0
        var summary = ""
        var i = startIndex

        while i < lines.count {
            let metaLine = lines[i]
            if metaLine.hasPrefix("\t") { break }
            if metaLine.hasPrefix("author ") {
                author = String(metaLine.dropFirst(7))
            } else if metaLine.hasPrefix("author-time ") {
                if let ts = TimeInterval(metaLine.dropFirst(12)) { timestamp = ts }
            } else if metaLine.hasPrefix("summary ") {
                summary = String(metaLine.dropFirst(8))
            }
            i += 1
        }

        let info = BlameCommitInfo(author: author, date: Date(timeIntervalSince1970: timestamp), summary: summary)
        return (info, i + 1) // skip past the content line
    }

    func parsePorcelainBlame(_ output: String) -> [BlameLine] {
        var result: [BlameLine] = []
        let lines = output.components(separatedBy: "\n")
        var commitInfo: [String: BlameCommitInfo] = [:]

        var i = 0
        while i < lines.count {
            let line = lines[i]
            guard !line.isEmpty else { i += 1; continue }

            let headerParts = line.split(separator: " ", maxSplits: 4)
            guard headerParts.count >= 3,
                  headerParts[0].count >= 8,
                  let finalLine = Int(headerParts[2]) else {
                i += 1; continue
            }

            let sha = String(headerParts[0])
            i += 1

            if commitInfo[sha] == nil {
                let (info, nextIndex) = parseCommitMetadata(lines: lines, from: i)
                commitInfo[sha] = info
                i = nextIndex
            } else {
                while i < lines.count && !lines[i].hasPrefix("\t") { i += 1 }
                i += 1
            }

            if let info = commitInfo[sha] {
                result.append(BlameLine(
                    lineNumber: finalLine, commitHash: sha,
                    author: info.author, date: info.date, summary: info.summary
                ))
            }
        }

        result.sort { $0.lineNumber < $1.lineNumber }
        return result
    }

    // MARK: - Process

    private func runGit(_ arguments: [String], at workingDirectory: String) async -> String {
        guard let executable = await Task.detached(priority: .userInitiated, operation: { WorkspaceGit.executable() }).value else { return "" }
        let result = await GitService.runProcess(
            executable: executable.path, arguments: arguments, workingDirectory: workingDirectory
        )
        return result.stdout
    }
}
