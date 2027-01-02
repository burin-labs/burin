//
//  WorkspaceSearchNativeBackend.swift
//  BurinCore
//

import Foundation

/// The pure-Swift fallback, so search works on a machine with no ripgrep.
///
/// It has no walker worth preserving, so it enumerates directly and asks git
/// about the ignore set. It matches the pattern as a regular expression: the
/// version this replaced used `line.contains(pattern)`, which quietly
/// answered a different question than every other backend.
struct WorkspaceSearchNativeBackend: WorkspaceSearchBackend {
    static let name = "native"

    let projectRoot: String
    let fileManager: FileManager
    let process: WorkspaceSearchProcess

    init(projectRoot: String, fileManager: FileManager) {
        self.projectRoot = projectRoot
        self.fileManager = fileManager
        self.process = WorkspaceSearchProcess(workingDirectory: projectRoot)
    }

    func candidateFiles(under root: String) -> [String]? {
        var walked: [String] = []
        enumerate(root, into: &walked)
        let ignored = gitIgnoredPaths(walked, root: root)
        return walked.filter { !ignored.contains($0) }.sorted()
    }

    func scan(
        _ request: WorkspaceSearchRequest, candidates: Set<String>
    ) throws -> [WorkspaceSearchMatch] {
        let matcher: NSRegularExpression
        do {
            matcher = try NSRegularExpression(
                pattern: request.pattern,
                options: request.caseInsensitive ? [.caseInsensitive] : []
            )
        } catch {
            // ripgrep rejects an unparseable pattern too. Reporting it is what
            // keeps the fallback from quietly matching the pattern as literal
            // text and answering a different question.
            throw WorkspaceSearchBackendFailure(message: "invalid regular expression")
        }

        var matches: [WorkspaceSearchMatch] = []
        for path in candidates.sorted() {
            guard matches.count < request.maxMatches else { break }
            guard let data = fileManager.contents(atPath: path),
                  let content = String(data: data, encoding: .utf8)
            else { continue }
            let relative = WorkspaceSearchScope.relativePath(of: path, under: projectRoot)
            for (index, line) in content.components(separatedBy: "\n").enumerated() {
                guard matches.count < request.maxMatches else { break }
                let range = NSRange(line.startIndex..<line.endIndex, in: line)
                guard matcher.firstMatch(in: line, range: range) != nil else { continue }
                matches.append(
                    WorkspaceSearchMatch(
                        path: relative,
                        line: index + 1,
                        text: line.trimmingCharacters(in: .whitespaces)
                    )
                )
            }
        }
        return matches
    }

    // MARK: - Walk

    /// Enumerate every file under `dirPath`, applying only the skips that do
    /// not depend on an ignore file. The repository's ignore set is applied
    /// afterwards in one batch, because asking git once per file is what made
    /// honoring `.gitignore` look too expensive to bother with.
    private func enumerate(_ dirPath: String, into out: inout [String]) {
        guard let entries = try? fileManager.contentsOfDirectory(atPath: dirPath) else { return }
        for entry in entries {
            guard !WorkspaceSearchIgnorePolicy.skipsWithoutConsultingIgnoreFiles(entryName: entry)
            else { continue }
            let fullPath = (dirPath as NSString).appendingPathComponent(entry)
            var isDir: ObjCBool = false
            // As ripgrep does, a link is left alone.
            guard !ProjectFile.isLink(fullPath),
                  fileManager.fileExists(atPath: fullPath, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                enumerate(fullPath, into: &out)
            } else {
                out.append(fullPath)
            }
        }
    }

    /// Which candidates the repository's own `.gitignore` rules exclude.
    ///
    /// git is asked rather than reimplemented: gitignore precedence, negation,
    /// and directory semantics are subtle enough that a second implementation
    /// would be a second answer. Two things narrow git's reply to the policy.
    /// `core.excludesFile` is pointed at nothing, which removes the user's
    /// personal global ignores — they are frequently *named* `.gitignore`, so
    /// filtering them by source alone would not be sound. And `--verbose`
    /// names the file each rule came from, so rules from `.git/info/exclude`
    /// are dropped as local repository configuration. Outside a repository git
    /// fails and nothing is filtered, which is the contract's unfiltered case.
    private func gitIgnoredPaths(_ candidates: [String], root: String) -> Set<String> {
        guard !candidates.isEmpty else { return [] }
        let payload = Data((candidates.joined(separator: "\0") + "\0").utf8)
        let arguments = [
            "-C", root,
            "-c", "core.excludesFile=/dev/null",
            "check-ignore", "--verbose", "-z", "--stdin"
        ]
        guard let launch = ProjectGit.launch(
            arguments, at: root, trusted: false
        ), let result = try? process.run(
            executable: launch.executable, arguments: launch.arguments,
            environment: launch.environment, standardInput: payload
        ), result.exitCode == 0 || result.exitCode == 1 else {
            return []
        }
        return Self.checkIgnoreVerboseOutput(result.stdout, root: root)
    }

    /// Parse `check-ignore --verbose -z`: NUL-separated records of
    /// `source, line, pattern, pathname`. Only rules sourced from a
    /// `.gitignore` are honored. Pathnames come back exactly as they were
    /// submitted, which is why absolute input yields absolute output.
    static func checkIgnoreVerboseOutput(_ stdout: String, root: String) -> Set<String> {
        var ignored: Set<String> = []
        let fields = stdout.components(separatedBy: "\0")
        var index = 0
        while index + 3 < fields.count {
            let source = fields[index]
            let pathname = fields[index + 3]
            index += 4
            guard source.hasSuffix(".gitignore"), !pathname.isEmpty else { continue }
            ignored.insert(
                pathname.hasPrefix("/")
                    ? pathname
                    : (root as NSString).appendingPathComponent(pathname)
            )
        }
        return ignored
    }
}
