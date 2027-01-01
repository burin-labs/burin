//
//  WorkspaceSearchBackend.swift
//  BurinCore
//

import Foundation

/// A backend could not run the search it was given. Distinct from finding
/// nothing, which is an answer.
struct WorkspaceSearchBackendFailure: Error {
    let message: String
}

/// What a backend must provide to qualify to run a workspace search.
///
/// Search used to run on whichever executable happened to be installed, each
/// interpreting the request its own way, and the only thing holding them
/// together was that every implementation was supposed to be careful. The
/// three obligations the contract actually needs are requirements here
/// instead:
///
/// 1. A backend **enumerates** its candidates under the ignore policy rather
///    than returning an answer. It never sees the glob.
/// 2. It **scans only** the files it is handed, so the selection it did not
///    make cannot be widened by the walk it did.
/// 3. It never reports a count. The owner counts what it selected, which is
///    why two backends cannot disagree about `filesSearched` — not because
///    both are careful, but because neither is consulted.
///
/// A backend that cannot express all three does not qualify. `git grep` is
/// the worked example: it could not accept a candidate list or report a
/// count, so it was deleted rather than wrapped.
protocol WorkspaceSearchBackend {
    /// Diagnostic only. It must never change which files are in scope.
    static var name: String { get }

    /// Every file this backend's walk reaches under `root`, honoring
    /// ``WorkspaceSearchIgnorePolicy`` and nothing else. The glob is
    /// deliberately not a parameter.
    ///
    /// Returns `nil` when the backend is unavailable on this machine, which
    /// is the only condition that should fall through to another backend.
    func candidateFiles(under root: String) -> [String]?

    /// Matches for `request`, restricted to `candidates`.
    func scan(
        _ request: WorkspaceSearchRequest, candidates: Set<String>
    ) throws -> [WorkspaceSearchMatch]
}

/// Shared subprocess plumbing for backends that shell out.
struct WorkspaceSearchProcess {
    let workingDirectory: String

    func run(
        executable: String, arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment, standardInput: Data? = nil
    ) throws -> SubprocessDrainResult {
        try SubprocessDrain.run(
            executable: executable,
            arguments: arguments,
            currentDirectory: workingDirectory,
            environment: environment,
            timeout: 20,
            standardInput: standardInput.map(SubprocessInput.data) ?? .nullDevice,
            drainQueueLabel: "burin.search.drain"
        )
    }
}
