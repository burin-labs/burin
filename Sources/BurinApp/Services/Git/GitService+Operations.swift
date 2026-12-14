//
//  GitService+Operations.swift
//  burin
//
//  Commit, push, pull, diff, staging, and merge operations.
//

import Foundation

extension GitService {

    // MARK: - Commit / Push / Pull Operations

    func getChangedFiles() async -> [GitFileChange] {
        guard let root = projectRoot else { return [] }
        let output = await runGit(["status", "--porcelain"], at: root)
        guard !output.isEmpty else { return [] }
        return parseStatusOutput(output)
    }

    func stage(files: [String]) async throws {
        guard let root = projectRoot else { throw GitError.noProjectRoot }
        let result = await runGitWithStatus(["add"] + files, at: root)
        if result.exitCode != 0 { throw GitError.commandFailed("git add failed: \(result.stderr)") }
    }

    func stageAll() async throws {
        guard let root = projectRoot else { throw GitError.noProjectRoot }
        let result = await runGitWithStatus(["add", "-A"], at: root)
        if result.exitCode != 0 { throw GitError.commandFailed("git add -A failed: \(result.stderr)") }
    }

    func unstage(files: [String]) async throws {
        guard let root = projectRoot else { throw GitError.noProjectRoot }
        let result = await runGitWithStatus(["reset", "HEAD", "--"] + files, at: root)
        if result.exitCode != 0 { throw GitError.commandFailed("git reset failed: \(result.stderr)") }
    }

    /// Commit the staged index. `author` (a `Name <email>` string) routes
    /// the commit to a specific author — used by the disclosure flow's
    /// bot mode to author as the Burin agent; `nil` keeps the repo's
    /// configured author.
    func commit(message: String, author: String? = nil) async throws {
        guard let root = projectRoot else { throw GitError.noProjectRoot }
        var args = ["commit", "-m", message]
        if let author, !author.isEmpty {
            args += ["--author", author]
        }
        let result = await runGitWithStatus(args, at: root)
        if result.exitCode != 0 { throw GitError.commandFailed("git commit failed: \(result.stderr)") }
    }

    func push() async throws {
        guard let root = projectRoot else { throw GitError.noProjectRoot }
        let result = await runGitWithStatus(["push"], at: root)
        if result.exitCode != 0 { throw GitError.commandFailed("git push failed: \(result.stderr)") }
    }

    func pull() async throws {
        guard let root = projectRoot else { throw GitError.noProjectRoot }
        let result = await runGitWithStatus(["pull"], at: root)
        if result.exitCode != 0 { throw GitError.commandFailed("git pull failed: \(result.stderr)") }
    }

    func diff(for file: String, staged: Bool = false) async -> String {
        guard let root = projectRoot else { return "" }
        var args = ["diff"]
        if staged { args.append("--cached") }
        args += ["--", file]
        return await runGit(args, at: root)
    }

    func diff(filePath: String) async -> String? {
        guard let root = projectRoot else { return nil }
        let output = await runGit(["diff", "--", filePath], at: root)
        return output.isEmpty ? nil : output
    }

    func diffCached(filePath: String) async -> String? {
        guard let root = projectRoot else { return nil }
        let output = await runGit(["diff", "--cached", "--", filePath], at: root)
        return output.isEmpty ? nil : output
    }

    func showFile(atCommit commit: String, filePath: String) async -> String? {
        guard let root = projectRoot else { return nil }
        let result = await runGitWithStatus(["show", "\(commit):\(filePath)"], at: root)
        guard result.exitCode == 0 else { return nil }
        return result.stdout
    }

    func discardChanges(filePath: String) async throws {
        guard let root = projectRoot else { throw GitError.noProjectRoot }
        let result = await runGitWithStatus(["checkout", "--", filePath], at: root)
        if result.exitCode != 0 { throw GitError.commandFailed("git checkout failed: \(result.stderr)") }
    }

    // MARK: - Project Diff View Helpers

    func getChangedFilesForDiff(projectRoot: String) async -> [GitFileChange] {
        let output = await runGit(["status", "--porcelain"], at: projectRoot)
        guard !output.isEmpty else { return [] }
        return parseStatusOutput(output)
    }

    func diffForProjectView(filePath: String, staged: Bool, projectRoot: String) async -> [DiffHunk] {
        let relativePath = filePath.replacingOccurrences(of: projectRoot + "/", with: "")
        var args = ["diff"]
        if staged { args.append("--cached") }
        args += ["--", relativePath]

        let output = await runGit(args, at: projectRoot)

        if output.isEmpty {
            let content: String
            do {
                content = try String(contentsOfFile: filePath, encoding: .utf8)
            } catch CocoaError.fileReadNoSuchFile {
                return []
            } catch {
                gitServiceLogger.error("Failed to read file for project diff fallback: \(filePath) (\(error.localizedDescription))")
                return []
            }
            return DiffEngine.diff(oldText: "", newText: content)
        }

        return parseDiffOutput(output)
    }

    func stageFiles(_ paths: [String]) async {
        guard let root = projectRoot else { return }
        let relativePaths = paths.map { $0.replacingOccurrences(of: root + "/", with: "") }
        _ = await runGitWithStatus(["add"] + relativePaths, at: root)
    }

    func unstageFiles(_ paths: [String]) async {
        guard let root = projectRoot else { return }
        let relativePaths = paths.map { $0.replacingOccurrences(of: root + "/", with: "") }
        _ = await runGitWithStatus(["reset", "HEAD", "--"] + relativePaths, at: root)
    }

    func discardChangesQuietly(filePath: String) async {
        guard let root = projectRoot else { return }
        let relative = filePath.replacingOccurrences(of: root + "/", with: "")
        _ = await runGitWithStatus(["checkout", "--", relative], at: root)
    }

    // MARK: - Merge branch info

    func getMergeBranches(at projectRoot: String) async -> (current: String, incoming: String) {
        let current = await getCurrentBranch(at: projectRoot)

        if let incoming = extractIncomingFromMergeMsg(projectRoot: projectRoot) {
            return (current: current, incoming: incoming)
        }

        if let incoming = await extractIncomingFromMergeHead(projectRoot: projectRoot) {
            return (current: current, incoming: incoming)
        }

        return (current: current, incoming: "incoming")
    }

    private func extractIncomingFromMergeMsg(projectRoot: String) -> String? {
        let mergeMsgPath = projectRoot + "/.git/MERGE_MSG"
        let mergeMsg: String
        do {
            mergeMsg = try String(contentsOfFile: mergeMsgPath, encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            gitServiceLogger.error("Failed to read MERGE_MSG at \(mergeMsgPath): \(error.localizedDescription)")
            return nil
        }
        guard
              let firstLine = mergeMsg.components(separatedBy: "\n").first,
              let startQuote = firstLine.range(of: "'"),
              let endQuote = firstLine.range(of: "'", range: startQuote.upperBound..<firstLine.endIndex) else {
            return nil
        }
        return String(firstLine[startQuote.upperBound..<endQuote.lowerBound])
    }

    private func extractIncomingFromMergeHead(projectRoot: String) async -> String? {
        let mergeHeadPath = projectRoot + "/.git/MERGE_HEAD"
        let mergeHead: String
        do {
            mergeHead = try String(contentsOfFile: mergeHeadPath, encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            gitServiceLogger.error("Failed to read MERGE_HEAD at \(mergeHeadPath): \(error.localizedDescription)")
            return nil
        }
        let sha = mergeHead.trimmingCharacters(in: .whitespacesAndNewlines)
        let nameRevOutput = await runGit(["name-rev", "--name-only", sha], at: projectRoot)
        let incoming = nameRevOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        return incoming.isEmpty ? nil : incoming
    }

    // MARK: - Status Parsing

    func parseStatusOutput(_ output: String) -> [GitFileChange] {
        var results: [GitFileChange] = []
        for line in output.components(separatedBy: "\n") where !line.isEmpty {
            guard line.count >= 3 else { continue }
            let indexChar = line[line.index(line.startIndex, offsetBy: 0)]
            let workTreeChar = line[line.index(line.startIndex, offsetBy: 1)]
            let pathStart = line.index(line.startIndex, offsetBy: 3)
            let filePath = String(line[pathStart...]).trimmingCharacters(in: .whitespaces)

            if indexChar != " " && indexChar != "?" {
                results.append(GitFileChange(path: filePath, status: changeStatus(from: indexChar), isStaged: true))
            }

            if workTreeChar != " " {
                if indexChar == "?" && workTreeChar == "?" {
                    results.append(GitFileChange(path: filePath, status: .untracked, isStaged: false))
                } else if workTreeChar != "?" {
                    results.append(GitFileChange(path: filePath, status: changeStatus(from: workTreeChar), isStaged: false))
                }
            }
        }
        return results
    }

    // MARK: - Diff Parsing

    func parseDiffOutput(_ output: String) -> [DiffHunk] {
        var hunks: [DiffHunk] = []
        var currentLines: [DiffLine] = []
        var oldStart = 1, newStart = 1
        var oldLine = 1, newLine = 1

        for line in output.components(separatedBy: "\n") {
            if line.hasPrefix("@@") {
                if !currentLines.isEmpty {
                    hunks.append(DiffHunk(lines: currentLines, oldStart: oldStart, newStart: newStart))
                    currentLines = []
                }
                let parts = line.components(separatedBy: " ")
                if parts.count >= 3 {
                    oldStart = Int(parts[1].dropFirst().split(separator: ",").first ?? "1") ?? 1
                    newStart = Int(parts[2].dropFirst().split(separator: ",").first ?? "1") ?? 1
                    oldLine = oldStart
                    newLine = newStart
                }
            } else if line.hasPrefix("+") && !line.hasPrefix("+++") {
                currentLines.append(DiffLine(type: .addition, text: String(line.dropFirst()), oldLineNumber: nil, newLineNumber: newLine))
                newLine += 1
            } else if line.hasPrefix("-") && !line.hasPrefix("---") {
                currentLines.append(DiffLine(type: .deletion, text: String(line.dropFirst()), oldLineNumber: oldLine, newLineNumber: nil))
                oldLine += 1
            } else if line.hasPrefix(" ") || isContextLine(line) {
                let text = line.hasPrefix(" ") ? String(line.dropFirst()) : line
                currentLines.append(DiffLine(type: .context, text: text, oldLineNumber: oldLine, newLineNumber: newLine))
                oldLine += 1
                newLine += 1
            }
        }

        if !currentLines.isEmpty {
            hunks.append(DiffHunk(lines: currentLines, oldStart: oldStart, newStart: newStart))
        }
        return hunks
    }

    private func isContextLine(_ line: String) -> Bool {
        !line.hasPrefix("diff") && !line.hasPrefix("index") &&
        !line.hasPrefix("---") && !line.hasPrefix("+++") && !line.hasPrefix("\\")
    }
}
