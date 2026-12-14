//
//  WorkspaceSearchResult.swift
//  BurinCore
//

import Foundation

/// One matched line, addressed the way every Burin surface addresses files:
/// forward-slash separated and relative to the project root.
public struct WorkspaceSearchMatch: Equatable, Sendable {
    public let path: String
    public let line: Int
    public let text: String

    public init(path: String, line: Int, text: String) {
        self.path = path
        self.line = line
        self.text = text
    }
}

/// The result of a workspace search.
///
/// This structure is the contract. The human-readable string is a projection
/// rendered from it by ``rendered``, never assembled in parallel — a caller
/// that needs prose and a caller that needs data are reading the same facts.
public struct WorkspaceSearchResult: Equatable, Sendable {
    public let matches: [WorkspaceSearchMatch]
    /// Files the request selected, after path scoping, the glob, and the
    /// ignore policy. Zero means it selected nothing to look at, which is a
    /// different failure from examining files and finding no match — the
    /// distinction that made a mis-scoped glob read as an answer about
    /// content.
    ///
    /// This counts what the *request* selected rather than what a particular
    /// backend happened to open. Backends differ on incidentals — one skips a
    /// file it decides is binary, another fails to decode it — and a number
    /// defined by those incidentals could not be compared across backends,
    /// which is most of what it is for.
    public let filesSearched: Int
    /// Which backend scanned the bytes. Diagnostic only: it must never change
    /// which files were in scope.
    public let backend: String
    /// Set when the search could not run at all. A search that ran and found
    /// nothing is not a failure.
    public let failure: String?

    public init(
        matches: [WorkspaceSearchMatch],
        filesSearched: Int,
        backend: String,
        failure: String? = nil
    ) {
        self.matches = matches
        self.filesSearched = filesSearched
        self.backend = backend
        self.failure = failure
    }

    public var isFailure: Bool { failure != nil }

    /// The human-readable projection. Derived from the fields above so prose
    /// and data cannot disagree.
    public func rendered(pattern: String) -> String {
        if let failure {
            return failure
        }
        if matches.isEmpty {
            if filesSearched == 0 {
                return """
                    No files to search: the path and file glob together selected 0 files. \
                    Widen the glob or drop it, or check that the path is the directory you meant. \
                    (This is not a statement about whether '\(pattern)' appears in the project.)
                    """
            }
            return CoreToolExecutor.noMatchesMessage(pattern: pattern)
                + "\n\nSearched \(filesSearched) file(s)."
        }
        let lines = matches.map { "\($0.path):\($0.line): \($0.text)" }
        return "\(matches.count) match(es) in \(filesSearched) file(s) searched:\n\n"
            + lines.joined(separator: "\n")
    }
}
