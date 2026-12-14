//
//  WorkspaceSearchRipgrepBackend.swift
//  BurinCore
//

import Foundation

/// ripgrep, used for the two things it is genuinely better at: walking the
/// tree and scanning bytes.
///
/// It decides neither of the things the contract owns. The glob in particular
/// is never passed as `-g`: measured against ripgrep 15.2.0, `-g` is an
/// override that outranks `.gitignore`, so `rg --files -g '*.ts'` returns a
/// `.ts` file the repository ignores while the same walk without the glob
/// omits it. Forwarding the caller's glob would therefore make the glob act
/// as an un-ignore, and the backends would disagree precisely when a glob
/// selected something the ignore policy excluded.
struct WorkspaceSearchRipgrepBackend: WorkspaceSearchBackend {
    static let name = "ripgrep"

    let executablePath: String
    let projectRoot: String
    let process: WorkspaceSearchProcess

    init?(projectRoot: String) {
        guard let path = ExecutableResolver.resolve("rg") else { return nil }
        self.executablePath = path
        self.projectRoot = projectRoot
        self.process = WorkspaceSearchProcess(workingDirectory: projectRoot)
    }

    /// `rg --files` under the policy flags is the walk on its own, which is
    /// what makes the candidate set and the scan agree about which files
    /// exist.
    func candidateFiles(under root: String) -> [String]? {
        var args = ["--files"]
        args += WorkspaceSearchIgnorePolicy.ripgrepFlags
        args += ["--", root]
        guard let result = try? process.run(executable: executablePath, arguments: args),
              result.exitCode == 0 || result.exitCode == 1
        else { return nil }
        return result.stdout.components(separatedBy: "\n").filter { !$0.isEmpty }
    }

    func scan(
        _ request: WorkspaceSearchRequest, candidates: Set<String>
    ) throws -> [WorkspaceSearchMatch] {
        // `--null` separates the filename from the line number with a NUL, so
        // a path or a matched line containing a colon cannot be mis-split.
        var args = ["-n", "-H", "--no-heading", "--null"]
        args += WorkspaceSearchIgnorePolicy.ripgrepFlags
        args += ["--max-count=\(request.maxMatches)"]
        if request.caseInsensitive { args.append("-i") }
        args += ["--", request.pattern, request.scope.root]

        let result: SubprocessDrainResult
        do {
            result = try process.run(executable: executablePath, arguments: args)
        } catch SubprocessDrainError.timedOut {
            throw WorkspaceSearchBackendFailure(message: "ripgrep timed out")
        }
        // Exit 1 is "no matches", which is an answer, not a failure.
        guard result.exitCode == 0 || result.exitCode == 1 else {
            let message = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw WorkspaceSearchBackendFailure(
                message: message.isEmpty
                    ? "ripgrep exited with status \(result.exitCode)" : message
            )
        }

        var matches: [WorkspaceSearchMatch] = []
        for line in result.stdout.components(separatedBy: "\n") {
            guard matches.count < request.maxMatches,
                  let match = Self.match(
                    line: line, projectRoot: projectRoot, selecting: candidates
                  )
            else { continue }
            matches.append(match)
        }
        return matches
    }

    /// One `--null` match line: `path\0line:text`. A match in a file the
    /// owner did not select is dropped, which is what keeps ripgrep's wider
    /// walk from widening the answer.
    static func match(
        line: String, projectRoot: String, selecting candidates: Set<String>
    ) -> WorkspaceSearchMatch? {
        guard let nul = line.firstIndex(of: "\0") else { return nil }
        let path = String(line[line.startIndex..<nul])
        guard candidates.contains(path) else { return nil }
        let rest = line[line.index(after: nul)...]
        guard let colon = rest.firstIndex(of: ":"), let number = Int(rest[rest.startIndex..<colon])
        else { return nil }
        return WorkspaceSearchMatch(
            path: WorkspaceSearchScope.relativePath(of: path, under: projectRoot),
            line: number,
            text: String(rest[rest.index(after: colon)...])
        )
    }
}
