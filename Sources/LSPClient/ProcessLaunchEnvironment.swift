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

        for (key, value) in extras {
            environment[key] = value
        }
        return environment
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
}
