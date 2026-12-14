import Foundation

enum ProcessLaunchEnvironment {
    static func build(
        base: [String: String] = ProcessInfo.processInfo.environment,
        extras: [String: String] = [:]
    ) -> [String: String] {
        var environment = base

        #if os(macOS)
        let sourceKitPath = "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain"
        if FileManager.default.fileExists(atPath: sourceKitPath) {
            environment["SOURCEKIT_TOOLCHAIN_PATH"] = sourceKitPath
        }
        #endif

        applyDotnetDefaults(&environment)
        environment["PATH"] = mergedPath(base: environment["PATH"], homeDirectory: PlatformEnvironment.homeDirectory())

        for (key, value) in extras {
            environment[key] = value
        }
        return environment
    }

    static func runtimeCandidates(named name: String) -> [String] {
        pathPrefixes(homeDirectory: PlatformEnvironment.homeDirectory()).map { prefix in
            (prefix as NSString).appendingPathComponent(name)
        }
    }

    private static func mergedPath(base: String?, homeDirectory: String?) -> String {
        let currentPath = base ?? defaultPath
        let resolved = pathPrefixes(homeDirectory: homeDirectory)
        return (resolved + [currentPath]).joined(separator: PlatformEnvironment.pathListSeparator)
    }

    private static func pathPrefixes(homeDirectory: String?) -> [String] {
        var candidates: [String] = []

        #if os(macOS)
        candidates += ["/opt/homebrew/bin", "/usr/local/bin"]
        #elseif os(Linux)
        candidates += ["/usr/local/bin", "/usr/bin", "/bin"]
        #elseif os(Windows)
        if let localAppData = ProcessInfo.processInfo.environment["LOCALAPPDATA"], !localAppData.isEmpty {
            candidates.append((localAppData as NSString).appendingPathComponent("Programs"))
        }
        #endif

        if let homeDirectory {
            candidates += [
                "\(homeDirectory)/.local/bin",
                "\(homeDirectory)/.npm-global/bin",
                "\(homeDirectory)/.dotnet/tools",
                "\(homeDirectory)/go/bin"
            ]
            candidates += expandGlob("\(homeDirectory)/.nvm/versions/node/*/bin")
        }

        return candidates.filter { FileManager.default.fileExists(atPath: $0) }
    }

    private static func applyDotnetDefaults(_ environment: inout [String: String]) {
        guard let dotnetRoot = dotnetRootCandidate() else { return }
        if environment["DOTNET_ROOT", default: ""].isEmpty {
            environment["DOTNET_ROOT"] = dotnetRoot
        }
        #if os(macOS)
        if environment["DOTNET_ROOT_ARM64", default: ""].isEmpty {
            environment["DOTNET_ROOT_ARM64"] = dotnetRoot
        }
        #endif
    }

    private static func dotnetRootCandidate() -> String? {
        let candidates = [
            "/opt/homebrew/opt/dotnet/libexec",
            "/usr/local/share/dotnet",
            "/usr/share/dotnet"
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    private static func expandGlob(_ path: String) -> [String] {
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

    private static var defaultPath: String {
        #if os(Windows)
        return "C:\\Windows\\System32;C:\\Windows"
        #else
        return "/usr/local/bin:/usr/bin:/bin"
        #endif
    }
}
