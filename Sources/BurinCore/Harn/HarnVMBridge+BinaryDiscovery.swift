import Foundation

extension HarnVMBridge {
    /// Find the harn binary using the configured search order:
    /// explicit path -> BURIN_HARN_BINARY -> bundled in Resources/bin -> $PATH -> ~/.cargo/bin
    ///
    /// Burin should prefer its bundled runtime by default so preflight, tests,
    /// and live agent execution all share the same Harn VM/tool surface.
    public static func findHarnBinary(config: HarnVMConfig) -> String? {
        if let path = config.binaryPath,
           FileManager.default.isExecutableFile(atPath: path) {
            return path
        }

        if let override = ProcessInfo.processInfo.environment["BURIN_HARN_BINARY"],
           !override.isEmpty,
           FileManager.default.isExecutableFile(atPath: override) {
            return override
        }

        if let bundled = findBundledBinary(named: "harn") {
            return bundled
        }

        if config.searchPATH {
            if let path = ExecutableResolver.resolve("harn", includeCommonSearchPaths: false) { return path }
        }

        let cargoPath = (BurinPlatformPaths.homeDirectory as NSString)
            .appendingPathComponent(".cargo/bin/harn\(BurinPlatformPaths.executableSuffix)")
        if FileManager.default.isExecutableFile(atPath: cargoPath) {
            return cargoPath
        }

        return nil
    }

    /// Burin's own program, which every chat runs on: its `acp-serve` command
    /// decides what commands may read, write and connect to.
    public static let burinRuntimeBinaryName = "burin-cli"
    public static let burinRuntimeOverrideEnv = "BURIN_CLI_BINARY"

    /// Locate Burin's own program: `BURIN_CLI_BINARY` -> beside the executable,
    /// where `make swift-build` puts it -> the app bundle's `Contents/Helpers`.
    ///
    /// An override that names a path which is not executable returns `nil`
    /// rather than falling through. Someone who pointed the host at a
    /// specific runtime and mistyped it should see that runtime missing, not
    /// silently get a different one.
    public static func findBurinRuntimeBinary() -> String? {
        let environment = ProcessInfo.processInfo.environment
        if let override = environment[burinRuntimeOverrideEnv] {
            guard !override.isEmpty,
                  FileManager.default.isExecutableFile(atPath: override) else {
                return nil
            }
            return override
        }
        let folder = Bundle.main.executableURL?.deletingLastPathComponent()
        return [folder, folder?.deletingLastPathComponent().appendingPathComponent("Helpers")]
            .compactMap { $0?.appendingPathComponent(burinRuntimeBinaryName).path }
            .first(where: FileManager.default.isExecutableFile(atPath:))
    }

    /// What serves a chat. Only Burin's own program does; without it there is
    /// no chat. `BURIN_HARN_BINARY` chooses the Harn of Burin's helper runs.
    public static func findRuntimeLauncher() -> HarnRuntimeLauncher? {
        findBurinRuntimeBinary().map { HarnRuntimeLauncher(kind: .burin, binaryPath: $0) }
    }

    /// Look for a bundled binary. SwiftPM test/dev resources keep binaries in
    /// the BurinCore module bundle; packaged app releases relocate them to the
    /// app-level Contents/Resources/bin directory.
    ///
    /// Used by both HarnVMBridge and external callers (LSP, DAP discovery).
    public static func findBundledBinary(named name: String) -> String? {
        let binaryName = name.hasSuffix(BurinPlatformPaths.executableSuffix)
            ? name
            : name + BurinPlatformPaths.executableSuffix

        if let binDir = BurinCoreResources.bundle.resourceURL?
            .appendingPathComponent("bin", isDirectory: true) {
            let path = binDir.appendingPathComponent(binaryName).path
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }

        if let resourcePath = Bundle.main.resourcePath {
            let path = (resourcePath as NSString).appendingPathComponent("bin/\(binaryName)")
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }
}
