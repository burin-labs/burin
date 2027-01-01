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
        let path = includeCommonSearchPaths ? completedPath(environment: environment) : environment["PATH"]
        for directory in pathEntries(path) {
            let candidate = (directory as NSString).appendingPathComponent(executable)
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

    /// What macOS gives an app started from the Dock.
    static let systemFolders = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]

    /// The search path with the usual tool folders. Someone who set up a path
    /// keeps its order, and missing folders go at the end. With only the
    /// system's folders nobody chose an order, so the tool folders go in front,
    /// as in a terminal.
    public static func completedPath(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        completedPath(environment: environment, systemFolders: systemFolders)
    }

    static func completedPath(environment: [String: String], systemFolders: [String]) -> String {
        let own = pathEntries(environment["PATH"])
        let tools = commonSearchDirectories(environment: environment)
        let isBare = own.isEmpty || own == systemFolders
        let folders = isBare ? tools.filter { !systemFolders.contains($0) } + systemFolders : own + tools
        var seen = Set<String>()
        return folders.filter { seen.insert($0).inserted }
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

        return candidates.filter(isSafeToolFolder)
    }

    /// The folder exists, belongs to this person or the system, and nobody else
    /// may put a program there. Homebrew's is writable for administrators.
    static func isSafeToolFolder(_ path: String) -> Bool {
        let folder = (path as NSString).resolvingSymlinksInPath
        guard let facts = try? FileManager.default.attributesOfItem(atPath: folder),
              facts[.type] as? FileAttributeType == .typeDirectory else { return false }
        #if os(Windows)
        return true
        #else
        guard let owner = (facts[.ownerAccountID] as? NSNumber)?.uint32Value,
              let group = (facts[.groupOwnerAccountID] as? NSNumber)?.uint32Value,
              let mode = (facts[.posixPermissions] as? NSNumber)?.intValue else { return false }
        return onlyPersonOrSystemWrites(owner: owner, group: group, mode: mode, person: getuid())
        #endif
    }

    static func onlyPersonOrSystemWrites(owner: UInt32, group: UInt32, mode: Int, person: UInt32) -> Bool {
        #if os(macOS)
        let administrators: Set<UInt32> = [0, 80]
        #else
        // Many Linux systems give each person a group of their own.
        let administrators: Set<UInt32> = [0, person]
        #endif
        return [0, person].contains(owner) && mode & 0o002 == 0
            && (mode & 0o020 == 0 || administrators.contains(group))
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
