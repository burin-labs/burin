import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum ShellPathResolver {
    public static let userDefaultsKey = "burin_defaultShell"

    public struct Invocation: Sendable, Equatable {
        public let executablePath: String
        public let arguments: [String]
        public let commandArgumentIndex: Int
        public let shell: ShellDescriptor
    }

    public struct ShellDescriptor: Sendable, Equatable {
        public let id: String
        public let label: String
        public let path: String
        public let platform: String
        public let available: Bool
        public let supportsLogin: Bool
        public let supportsInteractive: Bool
        public let defaultArgs: [String]
        public let loginArgs: [String]
        public let source: String
    }

    public struct ShellCatalog: Sendable, Equatable {
        public let shells: [ShellDescriptor]
        public let defaultShellID: String?
        public let unavailableConfiguredShell: ShellDescriptor?
    }

    #if os(Windows)
    private static let fallbackShells = [
        "pwsh.exe",
        "powershell.exe",
        "cmd.exe"
    ]
    #else
    private static let fallbackShells = [
        "/bin/zsh",
        "/bin/bash",
        "/bin/sh",
        "/usr/bin/zsh",
        "/usr/bin/bash",
        "/usr/bin/sh",
        "/usr/bin/fish"
    ]
    #endif

    public static func preferredShell(
        configured: String? = UserDefaults.standard.string(forKey: userDefaultsKey),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        for shell in candidateShells(configured: configured, environment: environment) {
            if let resolved = resolvedExecutablePath(shell, environment: environment) {
                return resolved
            }
        }
        #if os(Windows)
        return environment["COMSPEC"] ?? "cmd.exe"
        #else
        return "/bin/sh"
        #endif
    }

    public static func availableShells(
        configured: String? = UserDefaults.standard.string(forKey: userDefaultsKey),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        availableShellDescriptors(configured: configured, environment: environment).map(\.path)
    }

    public static func availableShellDescriptors(
        configured: String? = UserDefaults.standard.string(forKey: userDefaultsKey),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [ShellDescriptor] {
        shellCatalog(configured: configured, environment: environment).shells
    }

    public static func shellCatalog(
        configured: String? = UserDefaults.standard.string(forKey: userDefaultsKey),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ShellCatalog {
        var descriptors: [ShellDescriptor] = []
        var seenIDs = Set<String>()

        for candidate in candidateShellsWithSource(configured: configured, environment: environment) {
            let descriptor = descriptor(for: candidate.path, source: candidate.source, environment: environment)
            guard descriptor.available, seenIDs.insert(descriptor.id).inserted else {
                continue
            }
            descriptors.append(descriptor)
        }

        if descriptors.isEmpty {
            descriptors.append(fallbackDescriptor(environment: environment))
        }

        let defaultShell = preferredShell(configured: configured, environment: environment)
        let defaultID = descriptors.first { $0.path == defaultShell }?.id
            ?? descriptors.first?.id

        let unavailableConfiguredShell = unavailableConfiguredDescriptor(
            configured: configured,
            environment: environment
        )

        return ShellCatalog(
            shells: descriptors,
            defaultShellID: defaultID,
            unavailableConfiguredShell: unavailableConfiguredShell
        )
    }

    public static func invocation(
        for command: String,
        login: Bool = false,
        configured: String? = UserDefaults.standard.string(forKey: userDefaultsKey),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Invocation {
        let shell = preferredShell(configured: configured, environment: environment)
        return invocation(
            for: command,
            shell: descriptor(for: shell, environment: environment),
            login: login
        )
    }

    public static func invocation(
        for command: String,
        shell descriptor: ShellDescriptor,
        login: Bool = false,
        interactive: Bool = false
    ) -> Invocation {
        var arguments = login && descriptor.supportsLogin && !descriptor.loginArgs.isEmpty
            ? descriptor.loginArgs
            : descriptor.defaultArgs
        if interactive && descriptor.supportsInteractive && !arguments.contains("-i") {
            arguments.insert("-i", at: 0)
        }
        let commandArgumentIndex = arguments.count
        arguments.append(command)
        return Invocation(
            executablePath: descriptor.path,
            arguments: arguments,
            commandArgumentIndex: commandArgumentIndex,
            shell: descriptor
        )
    }

    public static func descriptor(
        for path: String,
        source: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ShellDescriptor {
        let id = shellID(for: path)
        return ShellDescriptor(
            id: id,
            label: shellLabel(for: id),
            path: resolvedExecutablePath(path, environment: environment) ?? path,
            platform: platformName(),
            available: isExecutableShell(path, environment: environment),
            supportsLogin: supportsLogin(shellID: id),
            supportsInteractive: supportsInteractive(shellID: id),
            defaultArgs: defaultArgs(shellID: id),
            loginArgs: loginArgs(shellID: id),
            source: source ?? sourceFor(path: path, environment: environment)
        )
    }

    public static func descriptor(
        matchingID shellID: String,
        configured: String? = UserDefaults.standard.string(forKey: userDefaultsKey),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ShellDescriptor? {
        shellCatalog(configured: configured, environment: environment)
            .shells
            .first { $0.id == shellID }
    }

    @discardableResult
    public static func persistDefaultShell(
        shellID: String,
        userDefaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ShellDescriptor? {
        guard let descriptor = descriptor(matchingID: shellID, configured: nil, environment: environment),
              descriptor.available else {
            return nil
        }
        userDefaults.set(descriptor.path, forKey: userDefaultsKey)
        return descriptor
    }

    private static func candidateShells(
        configured: String?,
        environment: [String: String]
    ) -> [String] {
        #if os(Windows)
        return [configured, environment["SHELL"], environment["COMSPEC"], loginShell()].compactMap { $0 }
            + fallbackShells
        #else
        return [configured, environment["SHELL"], loginShell()].compactMap { $0 } + shellsFromEtcShells() + fallbackShells
        #endif
    }

    private static func candidateShellsWithSource(
        configured: String?,
        environment: [String: String]
    ) -> [(path: String, source: String)] {
        #if os(Windows)
        return [
            (configured, "configured"),
            (environment["SHELL"], "env"),
            (environment["COMSPEC"], "env"),
            (loginShell(), "login")
        ].compactMap { path, source in path.map { ($0, source) } }
            + fallbackShells.map { ($0, "fallback") }
        #else
        return [
            (configured, "configured"),
            (environment["SHELL"], "env"),
            (loginShell(), "login")
        ].compactMap { path, source in path.map { ($0, source) } }
            + shellsFromEtcShells().map { ($0, "etc_shells") }
            + fallbackShells.map { ($0, "fallback") }
        #endif
    }

    private static func shellsFromEtcShells() -> [String] {
        #if os(Windows)
        return []
        #else
        guard let contents = try? String(contentsOfFile: "/etc/shells", encoding: .utf8) else {
            return []
        }
        return contents
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        #endif
    }

    private static func isExecutableShell(
        _ path: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        resolvedExecutablePath(path, environment: environment) != nil
    }

    private static func resolvedExecutablePath(
        _ path: String,
        environment: [String: String]
    ) -> String? {
        guard !path.isEmpty else { return nil }
        return ExecutableResolver.resolve(
            path,
            environment: environment,
            includeCommonSearchPaths: false
        )
    }

    private static func fallbackDescriptor(environment: [String: String]) -> ShellDescriptor {
        #if os(Windows)
        let path = environment["COMSPEC"] ?? "cmd.exe"
        return descriptor(for: path, source: "fallback", environment: environment)
        #else
        return descriptor(for: "/bin/sh", source: "fallback", environment: environment)
        #endif
    }

    private static func unavailableConfiguredDescriptor(
        configured: String?,
        environment: [String: String]
    ) -> ShellDescriptor? {
        guard let configured, !configured.isEmpty, !isExecutableShell(configured, environment: environment) else {
            return nil
        }
        return descriptor(for: configured, source: "configured", environment: environment)
    }

    private static func sourceFor(path: String, environment: [String: String]) -> String {
        if path == UserDefaults.standard.string(forKey: userDefaultsKey) {
            return "configured"
        }
        if path == environment["SHELL"] || path == environment["COMSPEC"] {
            return "env"
        }
        if path == loginShell() {
            return "login"
        }
        if shellsFromEtcShells().contains(path) {
            return "etc_shells"
        }
        return "fallback"
    }

    private static func shellID(for path: String) -> String {
        let rawName = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let lower = rawName.lowercased()
        switch lower {
        case "windowspowershell", "powershell":
            return "powershell"
        case "pwsh":
            return "pwsh"
        case "cmd":
            return "cmd"
        case "bash", "zsh", "fish", "sh":
            return lower
        default:
            let scalars = lower.unicodeScalars.map { scalar -> String in
                let allowed = CharacterSet.alphanumerics.contains(scalar)
                return allowed ? String(scalar) : "-"
            }.joined()
            let id = scalars.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            return id.isEmpty ? "shell" : id
        }
    }

    private static func shellLabel(for id: String) -> String {
        switch id {
        case "pwsh": return "PowerShell 7"
        case "powershell": return "Windows PowerShell"
        case "cmd": return "cmd"
        default: return id
        }
    }

    private static func supportsLogin(shellID: String) -> Bool {
        !["cmd", "pwsh", "powershell"].contains(shellID)
    }

    private static func supportsInteractive(shellID: String) -> Bool {
        !["cmd", "pwsh", "powershell"].contains(shellID)
    }

    private static func defaultArgs(shellID: String) -> [String] {
        switch shellID {
        case "cmd":
            return ["/C"]
        case "pwsh", "powershell":
            return ["-NoProfile", "-Command"]
        default:
            return ["-c"]
        }
    }

    private static func loginArgs(shellID: String) -> [String] {
        supportsLogin(shellID: shellID) ? ["-l", "-c"] : defaultArgs(shellID: shellID)
    }

    private static func platformName() -> String {
        #if os(macOS)
        return "darwin"
        #elseif os(Linux)
        return "linux"
        #elseif os(Windows)
        return "windows"
        #else
        return "unknown"
        #endif
    }

    private static func loginShell() -> String? {
        #if canImport(Darwin)
        guard let passwd = getpwuid(getuid()), let shell = passwd.pointee.pw_shell else {
            return nil
        }
        let path = String(cString: shell)
        return path.isEmpty ? nil : path
        #elseif canImport(Glibc)
        guard let passwd = Glibc.getpwuid(Glibc.getuid()), let shell = passwd.pointee.pw_shell else {
            return nil
        }
        let path = String(cString: shell)
        return path.isEmpty ? nil : path
        #else
        return nil
        #endif
    }
}
