import Foundation

extension HarnVMBridge {
    public static let guardNeuralBinaryName = "harn-guard-neural"
    public static let guardNeuralBinaryOverrideEnv = "BURIN_HARN_GUARD_NEURAL_BINARY"

    /// Find the harn binary using the configured search order:
    /// explicit path -> BURIN_HARN_BINARY -> bundled in Resources/bin -> $PATH -> ~/.cargo/bin
    ///
    /// Burin should prefer its bundled runtime by default so preflight, tests,
    /// and live agent execution all share the same Harn VM/tool surface.
    public static func findHarnBinary(config: HarnVMConfig) -> String? {
        findPreferredHarnBinary(config: config, preferGuardNeural: false)
    }

    public static func findPreferredHarnBinary(config: HarnVMConfig, preferGuardNeural: Bool) -> String? {
        if let path = config.binaryPath,
           FileManager.default.isExecutableFile(atPath: path) {
            return path
        }

        if let override = ProcessInfo.processInfo.environment["BURIN_HARN_BINARY"],
           !override.isEmpty,
           FileManager.default.isExecutableFile(atPath: override) {
            return override
        }

        if preferGuardNeural, let guardNeural = findGuardNeuralCompanion(config: config) {
            return guardNeural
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

    public static func findGuardNeuralCompanion(config: HarnVMConfig = HarnVMConfig()) -> String? {
        if let override = ProcessInfo.processInfo.environment[guardNeuralBinaryOverrideEnv],
           !override.isEmpty,
           FileManager.default.isExecutableFile(atPath: override) {
            return override
        }

        if let bundled = findBundledBinary(named: guardNeuralBinaryName) {
            return bundled
        }

        if config.searchPATH,
           let path = ExecutableResolver.resolve(guardNeuralBinaryName, includeCommonSearchPaths: false) {
            return path
        }

        let cargoPath = (BurinPlatformPaths.homeDirectory as NSString)
            .appendingPathComponent(".cargo/bin/\(guardNeuralBinaryName)\(BurinPlatformPaths.executableSuffix)")
        if FileManager.default.isExecutableFile(atPath: cargoPath) {
            return cargoPath
        }

        return nil
    }

    /// Look for a bundled binary. SwiftPM test/dev resources keep binaries in
    /// the BurinCore module bundle; packaged app releases relocate them to the
    /// app-level Contents/Resources/bin directory.
    ///
    /// Used by both HarnVMBridge and external callers (LSP, DAP discovery).
    /// Burin's own runtime, staged in the app bundle beside the executable.
    ///
    /// This is the binary that owns confinement: its `acp-serve` subcommand
    /// resolves the sandbox profile and composes the read roots before the
    /// ACP server starts. See `HarnRuntimeLauncher` for why the IDE prefers
    /// it over `harn serve acp`.
    public static let burinRuntimeBinaryName = "burin-cli"
    public static let burinRuntimeOverrideEnv = "BURIN_CLI_BINARY"

    /// Locate the staged Burin runtime: `BURIN_CLI_BINARY` -> bundled in
    /// `Resources/bin` -> the app bundle's `Contents/Helpers`.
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
        if let bundled = findBundledBinary(named: burinRuntimeBinaryName) {
            return bundled
        }
        if let resourceURL = Bundle.main.resourceURL {
            let helper = resourceURL
                .deletingLastPathComponent()
                .appendingPathComponent("Helpers", isDirectory: true)
                .appendingPathComponent(burinRuntimeBinaryName)
                .path
            if FileManager.default.isExecutableFile(atPath: helper) {
                return helper
            }
        }
        return nil
    }

    /// Resolve which runtime serves this host's ACP session, and how.
    ///
    /// Burin's runtime wins by default, because it is the only spelling that
    /// reaches the sandbox profile resolver (bc#8381). Three cases keep the
    /// bare Harn runtime:
    ///
    /// - An explicit `binaryPath` or `BURIN_HARN_BINARY`. Someone naming a
    ///   runtime means that runtime; silently substituting another would make
    ///   the override unobservable.
    /// - A guard-neural preference. That companion is a Harn build with a
    ///   local classifier linked in, and there is no Burin-runtime spelling of
    ///   it. Choosing the guard model is choosing that binary.
    /// - No staged Burin runtime at all, which is the ordinary state of a
    ///   source checkout that has not built one.
    public static func findRuntimeLauncher(
        config: HarnVMConfig,
        preferGuardNeural: Bool = false
    ) -> HarnRuntimeLauncher? {
        let explicitHarnRuntime = (config.binaryPath?.isEmpty == false)
            || (ProcessInfo.processInfo.environment["BURIN_HARN_BINARY"]?.isEmpty == false)
        if !explicitHarnRuntime, !preferGuardNeural {
            if let burin = findBurinRuntimeBinary() {
                return HarnRuntimeLauncher(kind: .burin, binaryPath: burin)
            }
            if ProcessInfo.processInfo.environment[burinRuntimeOverrideEnv] != nil {
                return nil
            }
        }
        guard let harn = findPreferredHarnBinary(
            config: config,
            preferGuardNeural: preferGuardNeural
        ) else {
            return nil
        }
        return HarnRuntimeLauncher(kind: .harn, binaryPath: harn)
    }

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
