import Foundation

/// One row of `spec/toolchain-read-roots.toml`, the fixed extra read surface a
/// confined run gets for installed toolchains. The rows are generated; this
/// file resolves them against the host exactly as the TUI's runtime does.
struct ToolchainReadRoot: Sendable, Equatable {
    enum Anchor: Sendable, Equatable {
        case home
        case absolute
        case environment
    }

    let id: String
    let anchor: Anchor
    let path: String

    /// Matches the TUI runtime's cap on the registry's contribution.
    static let maximumResolved = 24

    /// Existing, canonical registry directories outside the writable workspace.
    static func resolved(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default,
        workspaceRoot: String? = nil
    ) -> [String] {
        // `$HOME` first, as the TUI runtime reads it, so an overridden home anchors the rows.
        let home = environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        let canonicalHome = canonicalPath(home) ?? home
        let workspace = workspaceRoot.flatMap(canonicalPath)
        var roots: [String] = []
        for row in registry {
            guard let root = row.resolve(environment: environment, home: canonicalHome, fileManager: fileManager),
                  !roots.contains(root) else { continue }
            roots.append(root)
            if roots.count >= maximumResolved { break }
        }
        guard let workspace else { return roots }
        return roots.filter { workspace != "/" && $0 != workspace && !$0.hasPrefix(workspace + "/") }
    }

    /// realpath(3), like Rust's `canonicalize`; Foundation's resolver drops `/private`.
    static func canonicalPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    func resolve(environment: [String: String], home: String?, fileManager: FileManager) -> String? {
        let candidate: String
        switch anchor {
        case .home:
            guard let home else { return nil }
            candidate = (home as NSString).appendingPathComponent(path)
        case .absolute:
            candidate = path
        case .environment:
            guard let value = environment[path], value.hasPrefix("/") else { return nil }
            candidate = value
        }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: candidate, isDirectory: &isDirectory), isDirectory.boolValue else {
            return nil
        }
        guard let canonical = Self.canonicalPath(candidate) else { return nil }
        // An environment row naming `/` or an ancestor of home would grant every credential directory.
        if anchor == .environment,
           canonical == "/" || home.map({ $0 == canonical || $0.hasPrefix(canonical + "/") }) == true {
            return nil
        }
        return canonical
    }
}
