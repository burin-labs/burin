import Foundation

public enum ExecutableResolver {
    public static func resolve(
        _ name: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        extraCandidates: [String] = [],
        includeCommonSearchPaths: Bool = true
    ) -> String? {
        let directCandidates = ([name] + extraCandidates).map(BurinPlatformPaths.expandHome)
        for candidate in directCandidates where looksLikePath(candidate) {
            if let resolved = executablePath(candidate) {
                return resolved
            }
        }

        let executable = executableName(name)
        var directories = pathEntries(environment["PATH"])
        if includeCommonSearchPaths {
            directories += commonSearchDirectories(environment: environment)
        }

        var seen = Set<String>()
        for directory in directories where !directory.isEmpty {
            let candidate = (directory as NSString).appendingPathComponent(executable)
            guard seen.insert(candidate).inserted else { continue }
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }

        return nil
    }

    public static func executableName(_ name: String) -> String {
        #if os(Windows)
        let suffix = BurinPlatformPaths.executableSuffix
        return name.lowercased().hasSuffix(suffix) ? name : name + suffix
        #else
        return name
        #endif
    }

    public static func pathEntries(_ path: String?) -> [String] {
        guard let path, !path.isEmpty else { return [] }
        return path
            .components(separatedBy: BurinPlatformPaths.pathListSeparator)
            .filter { !$0.isEmpty }
    }

    /// The search path with the usual tool folders added at the end. An app
    /// started from the Dock gets only the system's folders. What the person
    /// has keeps its place, so nothing of theirs is replaced.
    public static func completedPath(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        var seen = Set<String>()
        return (pathEntries(environment["PATH"]) + commonSearchDirectories(environment: environment))
            .filter { seen.insert($0).inserted }
            .joined(separator: BurinPlatformPaths.pathListSeparator)
    }

    /// The one list of folders where tools are usually installed.
    public static func commonSearchDirectories(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        let home = BurinPlatformPaths.homeDirectory(environment: environment)
        var candidates: [String] = []

        #if os(macOS)
        candidates += ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        #elseif os(Linux)
        candidates += ["/usr/local/bin", "/usr/bin", "/bin"]
        #elseif os(Windows)
        if let localAppData = environment["LOCALAPPDATA"], !localAppData.isEmpty {
            candidates.append((localAppData as NSString).appendingPathComponent("Programs"))
        }
        #endif

        candidates += [
            "\(home)/.local/bin",
            "\(home)/.cargo/bin",
            "\(home)/.npm-global/bin",
            "\(home)/.dotnet/tools",
            "\(home)/go/bin"
        ]
        // The newest Node first.
        candidates += expandGlob("\(home)/.nvm/versions/node/*/bin")
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }

        return candidates.filter { FileManager.default.fileExists(atPath: $0) }
    }

    public static func expandGlob(_ path: String) -> [String] {
        guard path.contains("*") else { return [path] }
        let pieces = path.split(separator: "*", maxSplits: 1, omittingEmptySubsequences: false)
        guard pieces.count == 2 else { return [] }
        let parent = String(pieces[0]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let suffix = String(pieces[1]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let directory = path.hasPrefix("/") ? "/" + parent : parent
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
            return []
        }
        return entries.compactMap { entry in
            let resolved = (directory as NSString).appendingPathComponent(entry + "/" + suffix)
            return FileManager.default.fileExists(atPath: resolved) ? resolved : nil
        }
    }

    private static func executablePath(_ path: String) -> String? {
        if FileManager.default.isExecutableFile(atPath: path) {
            return path
        }

        let suffixed = path + BurinPlatformPaths.executableSuffix
        guard suffixed != path, FileManager.default.isExecutableFile(atPath: suffixed) else {
            return nil
        }
        return suffixed
    }

    private static func looksLikePath(_ value: String) -> Bool {
        value.contains("/") || value.contains("\\")
    }

    private static func windowsQuoted(_ value: String) -> String {
        "\"\(value.replacingOccurrences(of: "\"", with: "\\\""))\""
    }
}
