import Foundation
import Darwin
import BurinCore
import LSPClient

/// Repository discovery belongs to the host: the pipeline cannot inspect
/// ancestors outside its workspace sandbox.
enum WorkspaceRepositoryMetadata {
    enum Presence: String {
        case present, absent, unknown
    }

    /// What the walk up from the workspace found.
    struct Observation: Equatable {
        let presence: Presence
        /// The nearest `.git` is in a parent of the workspace, not the
        /// workspace itself: the project is a subfolder of its repository.
        let startsAbove: Bool
    }

    static func presence(
        root: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Presence {
        observe(root: root, environment: environment).presence
    }

    static func observe(
        root: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Observation {
        let unknown = Observation(presence: .unknown, startsAbove: false)
        let overrides = ["GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR"]
        guard root.hasPrefix("/"),
              overrides.allSatisfy({ environment[$0, default: ""].isEmpty }),
              let resolved = root.withCString({ realpath($0, nil) }) else {
            return unknown
        }
        defer { free(resolved) }
        let workspace = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        var directory = workspace
        while true {
            let entry = directory.appendingPathComponent(".git").path
            var info = stat()
            if entry.withCString({ lstat($0, &info) }) == 0 {
                return Observation(presence: .present, startsAbove: directory.path != workspace.path)
            }
            guard errno == ENOENT else { return unknown }
            // Older Foundation versions give `/..` as the parent of `/`.
            let parent = directory.deletingLastPathComponent().standardizedFileURL
            if parent.path == directory.path { return Observation(presence: .absent, startsAbove: false) }
            directory = parent
        }
    }

    /// Only the Apple Git stub plus a failed xcode-select probe proves this
    /// specific missing-tools case. Other launch failures stay unknown.
    static func systemGitStubUnavailable(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default,
        developerToolsAvailable: () -> Bool? = developerToolsAvailable
    ) -> Bool {
        guard let path = environment["PATH"] else { return false }
        for directory in path.components(separatedBy: ":") {
            // An empty PATH component names the working directory, which this
            // host observation does not resolve on the caller's behalf.
            guard !directory.isEmpty else { return false }
            let candidate = URL(fileURLWithPath: directory).appendingPathComponent("git").path
            guard fileManager.isExecutableFile(atPath: candidate) else { continue }
            guard candidate == "/usr/bin/git" else { return false }
            return developerToolsAvailable() == false
        }
        return false
    }

    static func developerToolsAvailable() -> Bool? {
        GitExecutableResolver.developerToolsAvailable()
    }
}

/// Resolve a real Git executable without running the Apple developer-tools stub.
/// An unmeasured developer directory is not enough to safely launch the stub.
enum WorkspaceGit {
    static let unavailableMessage = String(localized: "Git is unavailable. Install Git or Apple's command line developer tools to use source control.")

    static func executable(
        searchDirectories: [String],
        developerToolsAvailable: () -> Bool,
        fileManager: FileManager = .default
    ) -> URL? {
        GitExecutableResolver.resolve(
            searchDirectories: searchDirectories,
            developerToolsAvailable: developerToolsAvailable,
            fileManager: fileManager
        ).map { URL(fileURLWithPath: $0) }
    }

    static func executable() -> URL? {
        GitExecutableResolver.resolve().map { URL(fileURLWithPath: $0) }
    }
}
