//
//  BurinArtifactCatalog.swift
//  BurinCore
//
//  Reader for the canonical classification of project-local `.burin/`
//  artifacts. The catalog itself is data, not code: it lives in
//  `Resources/burin-artifact-catalog.json` and is the SINGLE owner of the list.
//  This type and the Rust TUI's `burin_dir` module are both readers of that one
//  file — Swift through `BurinCoreResources.bundle`, Rust through
//  `include_str!` — so the `.burin/.gitignore` written by the IDE and the one
//  written by the TUI are byte-identical without a second list to keep in step.
//
//  The generated `.burin/.gitignore` denies everything by default and
//  re-includes only `sharedContext` artifacts. That direction is deliberate:
//  Burin writes agent state into arbitrary user repositories that never added
//  a `.burin/` ignore rule, so an enumerate-what-to-ignore list leaks every
//  newly invented artifact kind into the user's `git status` — and into every
//  ignore-aware file scan, where a managed checkout under `.burin/worktrees/`
//  dominates the match set. Denying by default makes a new artifact private the
//  day it is invented; only a deliberately shared one needs a catalog row.
//
//  `machineCache` and `localState` rows are therefore descriptive: `*` already
//  covers them. They still drive setup UX and host summaries, and a row nested
//  inside a shared directory is carved back out of the re-include.
//
//  ## Scope limit: repositories that exclude `.burin` at the root
//
//  Git and the `ignore` crate cannot re-include a path whose parent directory
//  is excluded. A repository whose own `.gitignore` excludes `.burin`
//  wholesale (`.burin/`, `.burin*/`, `**/.burin*/`) therefore stops the walker
//  before it ever descends, and the nested re-includes below cannot take
//  effect — every `.burin/` path stays invisible there, shared context
//  included.
//
//  So this marker governs `.burin/` only in repositories that do not already
//  exclude it at the root, which is the case it exists for: an arbitrary user
//  project that never had a `.burin/` rule. Burin's own development
//  repositories do exclude it wholesale, and that is a deliberate choice left
//  alone — rewriting those root rules into per-path negations would recreate
//  the parallel, drift-prone ignore maintenance this catalog exists to remove.
//  Code that must read shared context out of `.burin/` in such a repository
//  cannot rely on an ignore-aware scan finding it and has to bypass the
//  project ignore stack explicitly.
//

import Foundation

public enum BurinArtifactTrackingClass: String, Sendable, Decodable {
    case sharedContext
    case machineCache
    case localState
}

/// How a catalog row addresses the filesystem. The distinction is explicit
/// rather than encoded in a trailing slash, because the ignore-file writer has
/// to emit a different pattern shape for each.
public enum BurinArtifactKind: String, Sendable, Decodable {
    case file
    case directory
    /// A glob (e.g. `personas/**/events.ndjson`) that is neither.
    case pattern
}

public struct BurinArtifactRule: Equatable, Sendable, Decodable {
    /// Path under `.burin/`, without a trailing slash even for directories.
    public let path: String
    public let kind: BurinArtifactKind
    public let trackingClass: BurinArtifactTrackingClass
    public let description: String

    private enum CodingKeys: String, CodingKey {
        case path
        case kind
        case tracking
        case description
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decode(String.self, forKey: .path)
        kind = try container.decode(BurinArtifactKind.self, forKey: .kind)
        trackingClass = try container.decode(BurinArtifactTrackingClass.self, forKey: .tracking)
        description = try container.decode(String.self, forKey: .description)
    }

    /// Display form: directories keep the trailing slash readers expect.
    public var relativePath: String {
        kind == .directory ? "\(path)/" : path
    }

    public var displayPath: String {
        ".burin/\(relativePath)"
    }
}

/// The literal text of the generated marker, so the file's format has exactly
/// one description shared by both readers rather than a copy per language.
struct BurinMarkerFormat: Decodable {
    /// First line, and the ownership sentinel: a `.burin/.gitignore` that does
    /// not start with this was written by a human and is never overwritten.
    let header: String
    /// Emitted verbatim after the header, through the default-deny `*` and the
    /// `!.gitignore` that keeps this file itself visible.
    let preamble: [String]
    let nestedCarveOutComment: String
}

private struct BurinArtifactCatalogDocument: Decodable {
    let schemaVersion: Int
    let marker: BurinMarkerFormat
    let artifacts: [BurinArtifactRule]
}

public enum BurinArtifactCatalog {
    private static let catalogLog = BurinLogger(subsystem: "com.burin.code", category: "artifacts")

    /// `nil` only when the bundled resource is missing or unreadable — a
    /// packaging fault, pinned by `BurinArtifactCatalogTests`.
    private static let document: BurinArtifactCatalogDocument? = loadDocument()

    /// Every row, in catalog order. Callers that write ignore rules must treat
    /// an empty catalog as "write nothing" rather than "share nothing"; see
    /// `burinGitignoreContents`.
    public static let artifacts: [BurinArtifactRule] = document?.artifacts ?? []

    public static let sharedContextArtifacts: [BurinArtifactRule] =
        artifacts.filter { $0.trackingClass == .sharedContext }

    public static let machineCacheArtifacts: [BurinArtifactRule] =
        artifacts.filter { $0.trackingClass == .machineCache }

    public static let localStateArtifacts: [BurinArtifactRule] =
        artifacts.filter { $0.trackingClass == .localState }

    /// First line of the generated marker; also the ownership sentinel. Empty
    /// only when the catalog resource did not load, in which case no marker is
    /// written and nothing is compared against it.
    public static var markerHeader: String {
        document?.marker.header ?? ""
    }

    private static func loadDocument() -> BurinArtifactCatalogDocument? {
        guard let url = BurinCoreResources.bundle.url(
            forResource: "burin-artifact-catalog",
            withExtension: "json"
        ) else {
            catalogLog.error("burin-artifact-catalog.json missing from BurinCore resources")
            return nil
        }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(BurinArtifactCatalogDocument.self, from: data)
        } catch {
            catalogLog.error("burin-artifact-catalog.json is unreadable: \(error)")
            return nil
        }
    }

    /// The generated `.burin/.gitignore` body, or `nil` when the catalog did
    /// not load.
    ///
    /// Deny everything, re-include the shared context, then carve back out any
    /// local artifact that lives *inside* a shared directory (e.g.
    /// `personas/state/` under an otherwise-committed `personas/`). Git applies
    /// the last matching pattern, so ordering here is the precedence.
    ///
    /// `nil` rather than a partial body is the safe failure: a marker built
    /// from an empty catalog would be a bare `*`, which would ignore the very
    /// shared context the catalog exists to keep committable.
    ///
    /// Kept byte-identical with `burin_dir::gitignore_contents` in the Rust TUI.
    public static var burinGitignoreContents: String? {
        guard let marker = document?.marker, !sharedContextArtifacts.isEmpty else { return nil }

        var lines = [marker.header]
        lines.append(contentsOf: marker.preamble)

        for rule in sharedContextArtifacts.sorted(by: { $0.path < $1.path }) {
            if rule.kind == .directory {
                // Re-including a path inside an excluded directory requires
                // re-including the directory itself first, then its contents.
                lines.append("!\(rule.path)/")
                lines.append("!\(rule.path)/**")
            } else {
                lines.append("!\(rule.path)")
            }
        }

        let nested = (machineCacheArtifacts + localStateArtifacts)
            .map(\.relativePath)
            .sorted()
            .filter(nestedUnderSharedDirectory)
        if !nested.isEmpty {
            lines.append(marker.nestedCarveOutComment)
            lines.append(contentsOf: nested)
        }

        return lines.joined(separator: "\n") + "\n"
    }

    /// True when `entry` lives under a shared-context directory, and so would be
    /// re-included by that directory's `!dir/**` unless carved back out.
    private static func nestedUnderSharedDirectory(_ entry: String) -> Bool {
        sharedContextArtifacts
            .filter { $0.kind == .directory }
            .contains { entry.hasPrefix("\($0.path)/") }
    }

    public static func summaryDisplayPaths(
        for rules: [BurinArtifactRule],
        limit: Int = 4
    ) -> String {
        let preview = rules.prefix(limit).map(\.displayPath)
        guard !preview.isEmpty else { return ".burin/" }
        let remaining = rules.count - preview.count
        if remaining > 0 {
            return preview.joined(separator: ", ") + ", +\(remaining) more"
        }
        return preview.joined(separator: ", ")
    }
}
