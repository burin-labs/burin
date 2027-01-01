//
//  LSPServerRegistry.swift
//  BurinCore
//
//  Pure data model for LSP server discovery — no SwiftUI, no @MainActor.
//  Maps file extensions to LSP server executables. BurinApp's LanguageRegistry
//  wraps this with display metadata (icons, colors, highlighter kinds).
//

import Foundation

// MARK: - LSP Server Config (pure data)

public struct LSPServerCandidate: Codable {
    public let path: String
    public let extraArgs: [String]

    enum CodingKeys: String, CodingKey {
        case path
        case extraArgs
    }

    public init(_ path: String, extraArgs: [String] = []) {
        self.path = path
        self.extraArgs = extraArgs
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decode(String.self, forKey: .path)
        extraArgs = try container.decodeIfPresent([String].self, forKey: .extraArgs) ?? []
    }
}

public struct LSPSemanticProfile: Codable, Sendable, Equatable {
    public enum Readiness: String, Codable, Sendable {
        case initialized, quiescent, projectLoaded
    }

    public let readiness: Readiness
    public let initializationOptions: JSONValue?
    public let configurationSections: [String]?

    enum CodingKeys: String, CodingKey {
        case readiness, initializationOptions, configurationSections
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.readiness) {
            readiness = try container.decode(Readiness.self, forKey: .readiness)
        } else {
            readiness = .initialized
        }
        initializationOptions = container.contains(.initializationOptions)
            ? try container.decode(JSONValue.self, forKey: .initializationOptions) : nil
        configurationSections = container.contains(.configurationSections)
            ? try container.decode([String].self, forKey: .configurationSections) : nil
    }
}

public struct LSPLanguageConfig: Codable {
    public let languageId: String
    public let serverName: String
    public let candidates: [LSPServerCandidate]
    public let arguments: [String]
    public let fileExtensions: [String]
    public let semantic: LSPSemanticProfile?
    // Derived from the metadata entry's directory, never accepted from JSON.
    var scopeRoot: String?

    enum CodingKeys: String, CodingKey {
        case languageId, serverName, candidates, arguments, fileExtensions, semantic
    }

    public init(languageId: String, serverName: String, candidates: [LSPServerCandidate],
                arguments: [String], fileExtensions: [String], semantic: LSPSemanticProfile? = nil) {
        self.languageId = languageId
        self.serverName = serverName
        self.candidates = candidates
        self.arguments = arguments
        self.fileExtensions = fileExtensions
        self.semantic = semantic
    }
}

public struct ResolvedLSPServer: Sendable, Hashable {
    public let languageId: String
    public let serverName: String
    public let executablePath: String
    public let arguments: [String]
    public let fileExtensions: [String]
    public let workspaceRoot: String?

    public init(languageId: String, serverName: String, executablePath: String,
                arguments: [String], fileExtensions: [String], workspaceRoot: String? = nil) {
        self.languageId = languageId
        self.serverName = serverName
        self.executablePath = executablePath
        self.arguments = arguments
        self.fileExtensions = fileExtensions.map(LSPServerRegistry.normalizedExtension)
        self.workspaceRoot = workspaceRoot.map(LSPServerRegistry.normalizedPath)
    }

    public var sessionKey: String {
        workspaceRoot.map { "\(languageId)@\($0)" } ?? languageId
    }

    public func contains(path: String) -> Bool {
        guard let workspaceRoot else { return true }
        let normalized = LSPServerRegistry.normalizedPath(path)
        return normalized == workspaceRoot || normalized.hasPrefix(workspaceRoot + "/")
    }
}

// MARK: - Registry

public class LSPServerRegistry {
    private static let homePlaceholder = "$HOME"
    private static let bundledHarnPlaceholder = "$BUNDLED_HARN_LSP"
    private static let projectPlaceholder = "$PROJECT_ROOT"

    private let configs: [LSPLanguageConfig]

    /// Extension → candidates in preference order. A discovered server can
    /// fail at startup even when its binary exists; earlier routes remain as
    /// fallbacks instead of disappearing when metadata suggests a new one.
    private let extensionMap: [String: [LSPLanguageConfig]]

    public convenience init(configs: [LSPLanguageConfig]? = nil) {
        self.init(configGroups: [configs ?? Self.defaultConfigs()])
    }

    /// Each source chooses one server for an ambiguous extension. Later
    /// sources take priority, while earlier sources remain startup fallbacks.
    init(configGroups: [[LSPLanguageConfig]]) {
        let groups = configGroups.map { group in
            group.map { original in
                var config = original
                config.scopeRoot = config.scopeRoot.map(Self.normalizedPath)
                return config
            }
        }
        self.configs = groups.flatMap { $0 }
        var map: [String: [LSPLanguageConfig]] = [:]
        for group in groups {
            var selected: [String: [String: LSPLanguageConfig]] = [:]
            for config in group {
                for ext in config.fileExtensions {
                    selected[Self.normalizedExtension(ext), default: [:]][config.scopeRoot ?? ""] = config
                }
            }
            for (ext, scopes) in selected {
                map[ext, default: []].insert(contentsOf: scopes.keys.sorted().compactMap { scopes[$0] }, at: 0)
            }
        }
        self.extensionMap = map
    }

    /// One executable-selection policy for the IDE and BurinCore. A language
    /// server can run a project's build scripts or load its plugins, so none is
    /// offered until the workspace is trusted.
    public static func forProject(
        _ projectRoot: String,
        workspaceTrust: WorkspaceTrustLevel? = nil,
        installedExtensions: [InstalledExtension]? = nil
    ) -> LSPServerRegistry {
        let trusted = WorkspaceTrustStore.effectiveTrustLevel(
            projectRoot: projectRoot, explicitTrust: workspaceTrust
        ).allowsProjectCapabilities
        guard trusted else { return LSPServerRegistry(configGroups: []) }
        let root = WorkspaceTrustStore.normalizedProjectRoot(projectRoot)
        let builtins = defaultConfigs().map { withLocalCandidates($0, projectRoots: [root]) }
        let extensions = LSPExtensionConfigs.fromInstalled(
            installedExtensions ?? ExtensionStore().loadInstalled()
        )
        let suggestions = metadataConfigs(projectRoot: root, builtins: builtins)
        let overrides = projectConfigs(projectRoot: root)
        return LSPServerRegistry(configGroups: [builtins, extensions, suggestions, overrides])
    }

    /// Extensions are normalized here so contributed `.vendor` and built-in
    /// `vendor` spellings reach the same server.
    public var supportedExtensions: Set<String> {
        Set(extensionMap.keys)
    }

    /// Source configuration for display and catalog checks. Executable
    /// availability is answered separately by `resolve(forExtension:)`.
    public func configuration(forExtension ext: String) -> LSPLanguageConfig? {
        extensionMap[Self.normalizedExtension(ext)]?.first
    }

    public static func normalizedExtension(_ ext: String) -> String {
        ext.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
    }

    static func normalizedPath(_ path: String) -> String {
        var ancestor = URL(fileURLWithPath: BurinPlatformPaths.expandHome(in: path)).standardizedFileURL
        var suffix: [String] = []
        while !FileManager.default.fileExists(atPath: ancestor.path) {
            let parent = ancestor.deletingLastPathComponent()
            guard parent.path != ancestor.path else { break }
            suffix.append(ancestor.lastPathComponent)
            ancestor = parent
        }
        return suffix.reversed().reduce(WorkspaceTrustStore.normalizedProjectRoot(ancestor.path)) {
            ($0 as NSString).appendingPathComponent($1)
        }
    }

    /// Resolve installed candidates in preference order. Startup may still fail,
    /// so the manager tries each candidate before reporting unavailability.
    public func resolveCandidates(forExtension ext: String, sourcePath: String? = nil) -> [ResolvedLSPServer] {
        guard let configs = extensionMap[Self.normalizedExtension(ext)] else { return [] }
        let sourcePath = sourcePath.map(Self.normalizedPath)
        // Preserve source-group priority, ordering discovered scopes nearest first.
        let scoped = configs.filter { config in
            guard let sourcePath, let root = config.scopeRoot else { return true }
            return sourcePath == root || sourcePath.hasPrefix(root + "/")
        }
        let scopes = scoped.filter { $0.scopeRoot != nil }.sorted {
            ($0.scopeRoot?.count ?? 0) > ($1.scopeRoot?.count ?? 0)
        }
        var nextScope = scopes.makeIterator()
        let ordered = scoped.map { $0.scopeRoot == nil ? $0 : nextScope.next()! }
        var seen = Set<ResolvedLSPServer>()
        return ordered.flatMap { config in
            config.candidates.compactMap { candidate in
                guard FileManager.default.isExecutableFile(atPath: candidate.path) else { return nil }
                return ResolvedLSPServer(
                    languageId: config.languageId,
                    serverName: config.serverName,
                    executablePath: candidate.path,
                    arguments: candidate.extraArgs + config.arguments,
                    fileExtensions: config.fileExtensions,
                    workspaceRoot: config.scopeRoot
                )
            }
        }.filter { seen.insert($0).inserted }
    }

    /// The first installed candidate for display and compatibility callers.
    public func resolve(forExtension ext: String, sourcePath: String? = nil) -> ResolvedLSPServer? {
        resolveCandidates(forExtension: ext, sourcePath: sourcePath).first
    }

    /// Returns all language IDs that have a resolvable server on this machine.
    public func availableLanguages() -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for config in configs {
            guard !seen.contains(config.languageId) else { continue }
            if let ext = config.fileExtensions.first,
               resolveCandidates(forExtension: ext).contains(where: { $0.languageId == config.languageId }) {
                seen.insert(config.languageId)
                result.append(config.languageId)
            }
        }
        return result
    }

    /// Returns a file extension for a given language ID (for restart logic).
    public func extensionForLanguageId(_ languageId: String) -> String? {
        configs.last(where: { $0.languageId == languageId })?.fileExtensions.first.map(Self.normalizedExtension)
    }

    private static func withLocalCandidates(
        _ config: LSPLanguageConfig, projectRoots: [String]
    ) -> LSPLanguageConfig {
        let localDirectories = ["node_modules/.bin", ".venv/bin", "venv/bin", "bin"]
        let localCandidates = projectRoots.flatMap { projectRoot in
            config.candidates.flatMap { candidate -> [LSPServerCandidate] in
                // A venv always has python3, but may not have the `pylsp` module.
                // Treating that interpreter as a discovered server would mask a
                // working global pylsp installation and fail after selection.
                guard candidate.extraArgs.first != "-m" else { return [] }
                let name = (candidate.path as NSString).lastPathComponent
                guard !name.isEmpty, !name.hasPrefix("$") else { return [] }
                return localDirectories.map { directory in
                    let path = (projectRoot as NSString)
                        .appendingPathComponent("\(directory)/\(name)")
                    return LSPServerCandidate(path, extraArgs: candidate.extraArgs)
                }
            }
        }
        return LSPLanguageConfig(
            languageId: config.languageId,
            serverName: config.serverName,
            candidates: localCandidates + config.candidates,
            arguments: config.arguments,
            fileExtensions: config.fileExtensions,
            semantic: config.semantic
        )
    }

    private static func projectConfigs(projectRoot: String) -> [LSPLanguageConfig] {
        let path = (projectRoot as NSString).appendingPathComponent(".burin/lsp-servers.json")
        guard let data = FileManager.default.contents(atPath: path),
              let decoded = try? JSONDecoder().decode([LSPLanguageConfig].self, from: data) else {
            return []
        }
        return decoded.compactMap { config in
            guard !config.languageId.isEmpty,
                  !config.fileExtensions.isEmpty,
                  config.fileExtensions.allSatisfy({ !$0.isEmpty && !$0.contains("/") }) else {
                return nil
            }
            let candidates = config.candidates.compactMap { candidate -> LSPServerCandidate? in
                guard let path = expandPath(
                    candidate.path,
                    homeDirectory: BurinPlatformPaths.homeDirectory,
                    bundledHarnLSPPath: HarnVMBridge.findBundledBinary(named: "harn-lsp"),
                    projectRoot: projectRoot
                ), (path as NSString).isAbsolutePath else { return nil }
                return LSPServerCandidate(path, extraArgs: candidate.extraArgs)
            }
            guard !candidates.isEmpty else { return nil }
            return LSPLanguageConfig(
                languageId: config.languageId,
                serverName: config.serverName,
                candidates: candidates,
                arguments: config.arguments,
                fileExtensions: config.fileExtensions,
                semantic: config.semantic
            )
        }
    }

    private struct Suggestion {
        let languageId: String
        let command: String
        let arguments: [String]
        let extensions: [String]
        let directory: String
    }

    /// Intake suggestions are data, not commands. Only bare executable names
    /// with one unambiguous language mapping and a real installed binary are
    /// eligible. A project config can resolve a conflict explicitly.
    private static func metadataConfigs(
        projectRoot: String, builtins: [LSPLanguageConfig]
    ) -> [LSPLanguageConfig] {
        guard let store = DirectoryMetadataStore.load(from: projectRoot) else { return [] }
        var suggestions: [Suggestion] = []
        for (directory, metadata) in store.entries.sorted(by: { $0.key < $1.key }) {
            guard let directoryRoot = metadataDirectoryRoot(directory, projectRoot: projectRoot) else { continue }
            let rows = metadata.get(MetadataNamespace.toolchain, "languageServers")?.listValue ?? []
            for row in rows {
                guard let fields = row.dictValue,
                      let languageId = fields["languageId"]?.stringValue,
                      let command = fields["command"]?.stringValue,
                      let extensions = fields["fileExtensions"]?.stringList,
                      validIdentifier(languageId), validIdentifier(command) else { continue }
                guard let arguments = validatedMetadataArguments(
                    fields: fields, languageId: languageId,
                    command: command, builtins: builtins
                ) else { continue }
                let normalized = extensions.map(normalizedExtension)
                    .filter { validExtension($0) }
                guard !normalized.isEmpty else { continue }
                suggestions.append(Suggestion(
                    languageId: languageId, command: command,
                    arguments: arguments, extensions: normalized,
                    directory: directoryRoot
                ))
            }
        }
        var identitiesByExtension: [String: Set<String>] = [:]
        for suggestion in suggestions {
            for ext in suggestion.extensions {
                identitiesByExtension["\(suggestion.directory):\(ext)", default: []].insert(
                    "\(suggestion.languageId):\(suggestion.command):\(suggestion.arguments.joined(separator: "\u{1F}"))"
                )
            }
        }
        var byIdentity: [String: Suggestion] = [:]
        for suggestion in suggestions {
            let identity = "\(suggestion.directory):\(suggestion.languageId):\(suggestion.command):\(suggestion.arguments.joined(separator: "\u{1F}"))"
            if let previous = byIdentity[identity] {
                byIdentity[identity] = Suggestion(
                    languageId: suggestion.languageId,
                    command: suggestion.command,
                    arguments: suggestion.arguments,
                    extensions: Array(Set(previous.extensions + suggestion.extensions)).sorted(),
                    directory: suggestion.directory
                )
            } else {
                byIdentity[identity] = suggestion
            }
        }
        return byIdentity.keys.sorted().compactMap { identity -> LSPLanguageConfig? in
            guard let suggestion = byIdentity[identity] else { return nil }
            let extensions = suggestion.extensions.filter {
                identitiesByExtension["\(suggestion.directory):\($0)"]
                    == Set(["\(suggestion.languageId):\(suggestion.command):\(suggestion.arguments.joined(separator: "\u{1F}"))"])
            }
            guard !extensions.isEmpty else { return nil }
            let candidates = LSPExtensionConfigs.candidatePaths(
                for: suggestion.command,
                extensionBasePath: suggestion.directory,
                pathEnv: ProcessInfo.processInfo.environment["PATH"] ?? "",
                home: BurinPlatformPaths.homeDirectory
            ).map { LSPServerCandidate($0) }
            let roots = suggestion.directory == projectRoot ? [projectRoot] : [suggestion.directory, projectRoot]
            var config = withLocalCandidates(LSPLanguageConfig(
                languageId: suggestion.languageId,
                serverName: suggestion.command,
                candidates: candidates,
                arguments: suggestion.arguments,
                fileExtensions: extensions
            ), projectRoots: roots)
            config.scopeRoot = suggestion.directory
            guard config.candidates.contains(where: {
                FileManager.default.isExecutableFile(atPath: $0.path)
            }) else { return nil }
            return config
        }
    }

    private static func metadataDirectoryRoot(_ directory: String, projectRoot: String) -> String? {
        guard directory != "", directory != "." else { return projectRoot }
        guard !directory.hasPrefix("/"), !directory.contains("\\"), !directory.contains(":") else { return nil }
        let components = directory.split(separator: "/", omittingEmptySubsequences: false)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return WorkspaceTrustStore.normalizedProjectRoot((projectRoot as NSString).appendingPathComponent(directory))
    }

    private static func validatedMetadataArguments(
        fields: [String: MetadataValue], languageId: String,
        command: String, builtins: [LSPLanguageConfig]
    ) -> [String]? {
        let inherited = builtins.first { config in
            config.languageId == languageId && config.candidates.contains {
                URL(fileURLWithPath: $0.path).lastPathComponent == command
            }
        }?.arguments ?? []
        let arguments: [String]
        if let declared = fields["arguments"] {
            guard let parsed = declared.stringList else { return nil }
            arguments = parsed
        } else {
            arguments = inherited
        }
        guard arguments.count <= 32, arguments.allSatisfy({ argument in
            !argument.isEmpty && argument.utf8.count <= 4096
                && !argument.unicodeScalars.contains { $0.properties.generalCategory == .control }
        }) else { return nil }
        return arguments
    }

    private static func validIdentifier(_ value: String) -> Bool {
        guard let first = value.unicodeScalars.first,
              CharacterSet.letters.contains(first) else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._+-"))
        return value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func validExtension(_ value: String) -> Bool {
        guard let first = value.unicodeScalars.first,
              CharacterSet.alphanumerics.contains(first) else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_+-"))
        return value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    // MARK: - Resource-backed server configs

    public static func defaultConfigs() -> [LSPLanguageConfig] {
        let home = BurinPlatformPaths.homeDirectory
        let bundledHarnLSP = HarnVMBridge.findBundledBinary(named: "harn-lsp")
        return loadConfigs(homeDirectory: home, bundledHarnLSPPath: bundledHarnLSP)
    }

    static func loadConfigs(homeDirectory: String, bundledHarnLSPPath: String?) -> [LSPLanguageConfig] {
        guard let resourceURL = BurinCoreResources.bundle.url(forResource: "lsp-servers", withExtension: "json") else {
            preconditionFailure("Missing BurinCore resource: lsp-servers.json")
        }

        let decoder = JSONDecoder()
        do {
            let data = try Data(contentsOf: resourceURL)
            let decoded = try decoder.decode([LSPLanguageConfig].self, from: data)
            return decoded.compactMap { resolvePlaceholders(in: $0, homeDirectory: homeDirectory, bundledHarnLSPPath: bundledHarnLSPPath) }
        } catch {
            preconditionFailure("Failed to load lsp-servers.json: \(error)")
        }
    }

    private static func resolvePlaceholders(
        in config: LSPLanguageConfig,
        homeDirectory: String,
        bundledHarnLSPPath: String?
    ) -> LSPLanguageConfig? {
        let candidates = config.candidates.compactMap {
            resolvePlaceholders(in: $0, homeDirectory: homeDirectory, bundledHarnLSPPath: bundledHarnLSPPath)
        }
        guard !candidates.isEmpty else { return nil }
        return LSPLanguageConfig(
            languageId: config.languageId,
            serverName: config.serverName,
            candidates: candidates,
            arguments: config.arguments,
            fileExtensions: config.fileExtensions,
            semantic: config.semantic
        )
    }

    private static func resolvePlaceholders(
        in candidate: LSPServerCandidate,
        homeDirectory: String,
        bundledHarnLSPPath: String?
    ) -> LSPServerCandidate? {
        guard let path = expandPath(
            candidate.path,
            homeDirectory: homeDirectory,
            bundledHarnLSPPath: bundledHarnLSPPath
        ) else {
            return nil
        }
        return LSPServerCandidate(path, extraArgs: candidate.extraArgs)
    }

    private static func expandPath(
        _ rawPath: String,
        homeDirectory: String,
        bundledHarnLSPPath: String?,
        projectRoot: String? = nil
    ) -> String? {
        if rawPath == bundledHarnPlaceholder {
            return bundledHarnLSPPath
        }
        if rawPath == projectPlaceholder || rawPath.hasPrefix(projectPlaceholder + "/") {
            guard let projectRoot else { return nil }
            return projectRoot + String(rawPath.dropFirst(projectPlaceholder.count))
        }
        return rawPath.replacingOccurrences(of: homePlaceholder, with: homeDirectory)
    }
}
