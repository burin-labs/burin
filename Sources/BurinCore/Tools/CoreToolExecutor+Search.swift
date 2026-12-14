//
//  CoreToolExecutor+Search.swift
//  BurinCore
//
//  Project-wide regex search backing the `workspace.search` host
//  capability (see `HarnHostServer.handleWorkspaceSearch`).
//
//  Scope belongs to `WorkspaceSearchScope` and the ignore rules to
//  `WorkspaceSearchIgnorePolicy`. Backends enumerate and scan; what they may
//  and may not decide is stated as protocol requirements in
//  `WorkspaceSearchBackend`, and the driver below is the single place a
//  glob is applied and a file count is taken.
//
//  Outline / search-in-file / streaming-search variants were dispatched
//  through `CoreToolExecutor.toolHandlers` and migrated to Harn
//  pipelines; their corresponding `ast.outline` / structured-grep
//  handlers live in `HarnHostServer`.
//

import Foundation

/// Which backend executes a search.
///
/// Production always uses ``automatic``. Naming one exists so the conformance
/// matrix can put the *same* parsed request through each backend and compare
/// the answers — the comparison is only worth anything if both sides were
/// compiled by the production path rather than assembled by the test.
enum WorkspaceSearchBackendChoice {
    case automatic
    case ripgrep
    case native
}

extension CoreToolExecutor {

    /// Resolve a raw parameter dict into a search and run it.
    ///
    /// This is the single place raw parameters become a request, so the host
    /// capability and the string-returning tool below cannot disagree about
    /// what `path` or a glob meant.
    func workspaceSearch(
        _ input: [String: Any],
        backend: WorkspaceSearchBackendChoice = .automatic
    ) -> WorkspaceSearchResult {
        guard let pattern = input["pattern"] as? String, !pattern.isEmpty else {
            return Self.searchInputFailure("Missing required parameter: pattern")
        }
        let searchPath = resolvePath((input["path"] as? String) ?? "")
        if let err = validatePathForRead(searchPath) {
            return Self.searchInputFailure(err)
        }
        let request = WorkspaceSearchRequest(
            pattern: pattern,
            scope: WorkspaceSearchScope(root: searchPath, glob: input["file_glob"] as? String),
            caseInsensitive: (input["case_insensitive"] as? Bool) ?? false,
            maxMatches: (input["max_matches"] as? Int) ?? 100
        )
        switch backend {
        case .automatic:
            return search(request)
        case .ripgrep:
            guard let ripgrep = WorkspaceSearchRipgrepBackend(projectRoot: projectRoot),
                  let result = run(ripgrep, request)
            else { return Self.searchInputFailure("ripgrep is not installed") }
            return result
        case .native:
            return run(nativeBackend, request) ?? Self.searchInputFailure("native search failed")
        }
    }

    /// Run a workspace search on the best available backend.
    ///
    /// ripgrep is preferred for speed alone, never for semantics: it is
    /// driven through the same protocol as the fallback, so which executable
    /// is installed cannot change which files are in scope.
    func search(_ request: WorkspaceSearchRequest) -> WorkspaceSearchResult {
        if let ripgrep = WorkspaceSearchRipgrepBackend(projectRoot: projectRoot),
           let result = run(ripgrep, request) {
            return result
        }
        return run(nativeBackend, request)
            ?? Self.searchInputFailure("No search backend is available on this machine")
    }

    private var nativeBackend: WorkspaceSearchNativeBackend {
        WorkspaceSearchNativeBackend(projectRoot: projectRoot, fileManager: fm)
    }

    /// Drive one backend through the contract.
    ///
    /// Everything the two backends must agree on happens here: the glob is
    /// applied to the backend's enumeration, `filesSearched` is the size of
    /// what that selected, and the scan only ever sees files that survived
    /// both. A backend cannot get the count wrong because it never supplies
    /// one.
    ///
    /// Returns `nil` only when the backend is unavailable, which is the one
    /// case that should fall through to another backend. A backend that ran
    /// and failed reports its failure rather than silently handing the query
    /// to a different implementation.
    private func run<Backend: WorkspaceSearchBackend>(
        _ backend: Backend, _ request: WorkspaceSearchRequest
    ) -> WorkspaceSearchResult? {
        guard let walked = backend.candidateFiles(under: request.scope.root) else { return nil }
        let candidates = Set(walked.filter { request.scope.selects(absolutePath: $0) })

        // Nothing selected means nothing to scan. Saying so without launching
        // a search is both faster and exactly the answer.
        guard !candidates.isEmpty else {
            return WorkspaceSearchResult(matches: [], filesSearched: 0, backend: Backend.name)
        }
        do {
            let matches = try backend.scan(request, candidates: candidates)
            return WorkspaceSearchResult(
                matches: Array(matches.prefix(request.maxMatches)),
                filesSearched: candidates.count,
                backend: Backend.name
            )
        } catch let failure as WorkspaceSearchBackendFailure {
            return WorkspaceSearchResult(
                matches: [],
                filesSearched: candidates.count,
                backend: Backend.name,
                failure: Self.searchFailureMessage(
                    backendMessage: failure.message, pattern: request.pattern
                )
            )
        } catch {
            return nil
        }
    }

    private static func searchInputFailure(_ message: String) -> WorkspaceSearchResult {
        WorkspaceSearchResult(matches: [], filesSearched: 0, backend: "none", failure: message)
    }

    /// Legacy string-returning entry point. The prose is rendered from the
    /// structured result rather than assembled alongside it, so this and
    /// ``workspaceSearch(_:backend:)`` cannot drift apart.
    func searchCode(_ input: [String: Any]) -> (String, Bool) {
        let pattern = (input["pattern"] as? String) ?? ""
        let result = workspaceSearch(input)
        return (result.rendered(pattern: pattern), result.isFailure)
    }

    // MARK: - Messages

    static func noMatchesMessage(pattern: String) -> String {
        let hint = regexLiteralRetryHint(pattern: pattern).map { " \($0)" } ?? ""
        return "No matches found for '\(pattern)'\(hint)"
    }

    static func searchFailureMessage(backendMessage: String, pattern: String) -> String {
        let hint = regexLiteralRetryHint(pattern: pattern).map { " \($0)" } ?? ""
        return "Search failed: \(backendMessage)\(hint)"
    }

    static func regexLiteralRetryHint(pattern: String) -> String? {
        guard pattern.rangeOfCharacter(from: regexMetacharacters) != nil else { return nil }
        let escaped = NSRegularExpression.escapedPattern(for: pattern)
        guard escaped != pattern else { return nil }
        return "Search patterns are regular expressions. If you meant literal text, retry with `\(escaped)` or search for a simpler identifier."
    }

    private static let regexMetacharacters = CharacterSet(charactersIn: #"()[]{}.*+?^$|\"#)
}
