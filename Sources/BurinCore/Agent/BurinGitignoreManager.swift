//
//  BurinGitignoreManager.swift
//  burin
//
//  Manages gitignore behavior for the `.burin/` project directory.
//
//  ONE owner for the invariant "a project-local `.burin/` exists and is
//  self-ignoring". Every site that creates a project-local `.burin/` routes
//  through `ensureProjectBurinDirectory` instead of calling
//  `createDirectory` on a hand-built `.burin` path.
//
//  The generated marker denies everything and re-includes only the shared
//  project context, so agent state stays out of `git status` and out of
//  ignore-aware file scans even in a repo that never added a `.burin/` rule.
//  See `BurinArtifactCatalog` for why the catalog is written that direction.
//
//  `~/.burin` is the user's home configuration directory, NOT project-local,
//  and must never receive this marker — `*` there would ignore the user's own
//  config. Every entry point here takes a project root.
//
//  The Rust TUI owns the same invariant in
//  `crates/burin-tui/util/src/burin_dir.rs`.
//

import Foundation

public enum BurinGitignoreConfiguration: Equatable, Sendable {
    case projectIgnoresBurin
    case nestedBurinGitignore
}

public struct BurinGitignoreManager {
    /// `nil` when the artifact catalog resource did not load; see
    /// `BurinArtifactCatalog.burinGitignoreContents`.
    public static var burinGitignoreContents: String? {
        BurinArtifactCatalog.burinGitignoreContents
    }

    public static func configuration(projectRoot: String) -> BurinGitignoreConfiguration {
        if repositoryIgnoresBurin(projectRoot: projectRoot) {
            return .projectIgnoresBurin
        }
        return .nestedBurinGitignore
    }

    /// Check whether Burin is already configured for this project.
    public static func hasExistingPatterns(projectRoot: String) -> Bool {
        switch configuration(projectRoot: projectRoot) {
        case .projectIgnoresBurin:
            return true
        case .nestedBurinGitignore:
            let gitignorePath = (projectRoot as NSString).appendingPathComponent(".burin/.gitignore")
            guard let content = try? String(contentsOfFile: gitignorePath, encoding: .utf8),
                  let desired = burinGitignoreContents else {
                return false
            }
            return content.trimmingCharacters(in: .whitespacesAndNewlines)
                == desired.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// The project-local `.burin` path. Does not touch disk.
    public static func projectBurinDirectory(projectRoot: String) -> String {
        (projectRoot as NSString).appendingPathComponent(".burin")
    }

    /// URL projection of the project-local artifact path. Does not touch disk.
    public static func projectBurinDirectoryURL(projectRoot: String) -> URL {
        URL(fileURLWithPath: projectBurinDirectory(projectRoot: projectRoot), isDirectory: true)
    }

    /// Create `<projectRoot>/.burin` and make it self-ignoring and owner-only.
    /// Returns the directory path.
    ///
    /// Idempotent and cheap enough for hot paths: no subprocess, and the marker
    /// is only written when absent or when Burin's own generated body changed.
    @discardableResult
    public static func ensureProjectBurinDirectory(projectRoot: String) throws -> String {
        try ProjectHousekeeping.makeFolder(".burin", in: projectRoot)
    }

    /// Create `<projectRoot>/.burin/<relativePath>` and make the owning
    /// `.burin` self-ignoring and owner-only. Returns the created subdirectory
    /// path.
    ///
    /// Every level created under `.burin/` is restricted, not just the leaf:
    /// `withIntermediateDirectories` also creates the intermediates, and one
    /// left group/world-readable would expose the private leaf beneath it to a
    /// directory listing.
    @discardableResult
    public static func ensureProjectBurinSubdirectory(
        projectRoot: String,
        relativePath: String
    ) throws -> String {
        try ProjectHousekeeping.makeFolder(".burin/" + relativePath, in: projectRoot)
    }

    /// Configure ignore behavior for `.burin/`.
    /// If the repo already ignores `.burin/`, this is a no-op.
    /// Otherwise it creates or refreshes `.burin/.gitignore`.
    public static func appendPatterns(projectRoot: String) throws {
        switch configuration(projectRoot: projectRoot) {
        case .projectIgnoresBurin:
            return
        case .nestedBurinGitignore:
            try ensureProjectBurinDirectory(projectRoot: projectRoot)
        }
    }

    /// Write the marker unless a human owns the file. Best-effort by design:
    /// the caller asked for a directory, and failing to annotate it must never
    /// break the product — a caller that cannot write into the directory it
    /// just created will fail loudly on its own write.
    static func writeMarkerIfOwned(in folder: ProjectFolder) {
        // No catalog means no marker. A bare `*` built from an empty catalog
        // would ignore the shared context this whole mechanism protects.
        guard let desired = burinGitignoreContents else { return }
        let name = ".gitignore"
        do {
            if let entry = try folder.entry(name) {
                // A hand-written ignore file is the user's decision, and so is a
                // link, even to a file that is missing.
                guard entry.kind == .file,
                      let existing = String(data: try folder.read(name), encoding: .utf8),
                      existing != desired, existing.hasPrefix(BurinArtifactCatalog.markerHeader) else { return }
            }
            _ = try folder.write(
                Data(desired.utf8), name: name, path: ".burin/.gitignore", replacingReadOnly: false, keepingOtherNames: false
            )
        } catch {}
    }

    /// Does Git already exclude `.burin/` through an outside rule?
    ///
    /// Keep the directory suffix so directory-only rules work before creation.
    /// Git can also match that path against the nested marker's `*`, so inspect
    /// the winning rule's source rather than treating exit status as policy.
    /// Ignore the index so tracked context cannot conceal an exclusion rule.
    /// Respect configured personal excludes and `.git/info/exclude`: a nested
    /// marker cannot re-include children of a parent directory Git excludes.
    private static func repositoryIgnoresBurin(projectRoot: String) -> Bool {
        let gitDirectory = (projectRoot as NSString).appendingPathComponent(".git")
        guard FileManager.default.fileExists(atPath: gitDirectory) else {
            return false
        }
        guard let launch = ProjectGit.launch(
            ["-C", projectRoot, "check-ignore", "--no-index", "--verbose", "-z", "--stdin"],
            at: projectRoot, trusted: false
        ) else {
            return false
        }

        do {
            let result = try SubprocessDrain.run(
                executable: launch.executable,
                arguments: launch.arguments,
                currentDirectory: projectRoot,
                environment: launch.environment,
                timeout: 10,
                standardInput: .data(Data(".burin/\0".utf8)),
                drainQueueLabel: "burin.gitignore.drain"
            )
            guard result.exitCode == 0 else { return false }
            // --verbose -z returns source, line, pattern, pathname. Negations
            // are reported too; they do not exclude the directory.
            let fields = result.stdout.components(separatedBy: "\0")
            guard fields.count == 5, fields.last == "", fields[3] == ".burin/",
                  !fields[0].isEmpty, !fields[2].isEmpty,
                  !fields[2].hasPrefix("!") else { return false }
            let source = fields[0].hasPrefix("/")
                ? fields[0]
                : (projectRoot as NSString).appendingPathComponent(fields[0])
            let sourceURL = URL(fileURLWithPath: source).standardizedFileURL
            let burinURL = projectBurinDirectoryURL(projectRoot: projectRoot).standardizedFileURL
            return !sourceURL.path.hasPrefix(burinURL.path + "/")
        } catch {
            return false
        }
    }
}
