import Foundation

/// Canonical, leaf-level platform environment resolution.
///
/// `LSPClient` is a dependency-free leaf target (see `Package.swift`), so this
/// is the single source of truth for HOME and PATH-separator semantics across
/// the non-GUI stack. `BurinCore.BurinPlatformPaths` delegates UP the
/// dependency graph to this enum to avoid a second, drifting copy.
public enum PlatformEnvironment {
    /// Resolves the user's home directory from the given environment.
    ///
    /// Prefers a non-empty `HOME`; on Windows falls back to a non-empty
    /// `USERPROFILE`, then `HOMEDRIVE` + `HOMEPATH`. Finally falls back to
    /// `FileManager.default.homeDirectoryForCurrentUser.path`, returning `nil`
    /// only when that is empty.
    public static func homeDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        if let home = environment["HOME"], !home.isEmpty {
            return home
        }
        #if os(Windows)
        if let userProfile = environment["USERPROFILE"], !userProfile.isEmpty {
            return userProfile
        }
        if let drive = environment["HOMEDRIVE"], let path = environment["HOMEPATH"],
           !drive.isEmpty, !path.isEmpty {
            return drive + path
        }
        #endif
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return home.isEmpty ? nil : home
    }

    /// Separator used in `PATH`-style environment variables.
    public static var pathListSeparator: String {
        #if os(Windows)
        return ";"
        #else
        return ":"
        #endif
    }
}
