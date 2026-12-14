//
//  DAPAdapterCatalog.swift
//  BurinCore
//
//  Language → debug adapter catalog. Mirrors LSPServerRegistry but for DAP.
//  Loaded from Resources/dap-servers.json and consumed by BurinApp's
//  per-language debug launcher. Cross-platform — pure data types, no
//  AppKit/SwiftUI.
//

import Foundation

// MARK: - Value types

/// Shape of a concrete adapter binary or module on disk. `path` is a raw
/// string with placeholders (`$HOME`) expanded lazily by the registry.
///
/// - `moduleArgs` — path is a language runtime (python3), args run the
///   adapter as a module, e.g. `["-m", "debugpy.adapter"]`.
/// - `binaryArgs` — path is the adapter binary itself, args put it into
///   DAP mode, e.g. `dlv dap`.
/// - `runtime` — path is a script, `runtime` is the interpreter (`node`).
public struct DAPAdapterCandidate: Codable, Sendable, Equatable {
    public let path: String
    public let moduleArgs: [String]
    public let binaryArgs: [String]
    public let runtime: String?

    public init(path: String, moduleArgs: [String] = [], binaryArgs: [String] = [], runtime: String? = nil) {
        self.path = path
        self.moduleArgs = moduleArgs
        self.binaryArgs = binaryArgs
        self.runtime = runtime
    }

    enum CodingKeys: String, CodingKey {
        case path, moduleArgs, binaryArgs, runtime
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        moduleArgs = try c.decodeIfPresent([String].self, forKey: .moduleArgs) ?? []
        binaryArgs = try c.decodeIfPresent([String].self, forKey: .binaryArgs) ?? []
        runtime = try c.decodeIfPresent(String.self, forKey: .runtime)
    }
}

/// Per-OS install command set. Separate from the EnvironmentCatalog's
/// PlatformInstallCommands so adding a language to the debug catalog
/// does not require churn in the env scanner catalog.
public struct DAPPlatformInstallCommands: Codable, Sendable, Equatable {
    public var macOS: String?
    public var linuxApt: String?
    public var linuxPacman: String?
    public var windowsWinget: String?
    public var generic: String?

    public init(
        macOS: String? = nil,
        linuxApt: String? = nil,
        linuxPacman: String? = nil,
        windowsWinget: String? = nil,
        generic: String? = nil
    ) {
        self.macOS = macOS
        self.linuxApt = linuxApt
        self.linuxPacman = linuxPacman
        self.windowsWinget = windowsWinget
        self.generic = generic
    }

    public func command(for host: HostOS) -> String? {
        switch host {
        case .macOS: return macOS ?? generic
        case .linuxApt: return linuxApt ?? generic
        case .linuxPacman: return linuxPacman ?? linuxApt ?? generic
        case .linuxOther: return generic ?? linuxApt
        case .windows: return windowsWinget ?? generic
        case .unknown: return generic
        }
    }
}

/// Concrete fields a user may need to supply before launch. The editor UI
/// renders a prompt sheet driven by this list; adapters without exotic
/// needs declare just `["program", "args", "cwd"]`.
public enum DAPPromptField: String, Codable, Sendable, CaseIterable {
    case program
    case args
    case cwd
    case buildFlags
    case env
}

/// One language's debug configuration. The wire format is designed so new
/// languages drop in as JSON edits without touching Swift.
public struct DAPLanguageConfig: Codable, Sendable, Identifiable {
    public var id: String { languageId }

    public let languageId: String
    public let adapterName: String
    public let fileExtensions: [String]
    public let adapterType: String  // "module" | "binary"
    public let candidates: [DAPAdapterCandidate]
    public let verifyCommand: String?
    public let minimumVersion: String?
    public let launchKind: String  // "launch" | "attach"
    public let promptFields: [DAPPromptField]
    public let installCommands: DAPPlatformInstallCommands
    public let installHint: String?
    /// Raw default launch args merged into the DAP `launch` request. Stored
    /// as pre-serialized JSON data (not `[String: Any]`) so the struct stays
    /// `Sendable` and `Codable` without a union type.
    public let launchArgsJSON: Data

    public var defaultLaunchArgs: [String: Any] {
        (try? JSONSerialization.jsonObject(with: launchArgsJSON) as? [String: Any]) ?? [:]
    }

    enum CodingKeys: String, CodingKey {
        case languageId, adapterName, fileExtensions, adapterType, candidates
        case verifyCommand, minimumVersion, launchKind, launchArgs, promptFields
        case installCommands, installHint
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        languageId = try c.decode(String.self, forKey: .languageId)
        adapterName = try c.decode(String.self, forKey: .adapterName)
        fileExtensions = try c.decode([String].self, forKey: .fileExtensions)
        adapterType = try c.decodeIfPresent(String.self, forKey: .adapterType) ?? "binary"
        candidates = try c.decode([DAPAdapterCandidate].self, forKey: .candidates)
        verifyCommand = try c.decodeIfPresent(String.self, forKey: .verifyCommand)
        minimumVersion = try c.decodeIfPresent(String.self, forKey: .minimumVersion)
        launchKind = try c.decodeIfPresent(String.self, forKey: .launchKind) ?? "launch"
        promptFields = try c.decodeIfPresent([DAPPromptField].self, forKey: .promptFields)
            ?? [.program, .args, .cwd]
        installCommands = try c.decodeIfPresent(DAPPlatformInstallCommands.self, forKey: .installCommands)
            ?? DAPPlatformInstallCommands()
        installHint = try c.decodeIfPresent(String.self, forKey: .installHint)

        if let rawLaunch = try? c.decode(AnyDecodable.self, forKey: .launchArgs),
           let dict = rawLaunch.value as? [String: Any] {
            launchArgsJSON = (try? JSONSerialization.data(withJSONObject: dict)) ?? Data("{}".utf8)
        } else {
            launchArgsJSON = Data("{}".utf8)
        }
    }

    public init(
        languageId: String,
        adapterName: String,
        fileExtensions: [String],
        adapterType: String,
        candidates: [DAPAdapterCandidate],
        verifyCommand: String?,
        minimumVersion: String? = nil,
        launchKind: String = "launch",
        promptFields: [DAPPromptField] = [.program, .args, .cwd],
        installCommands: DAPPlatformInstallCommands = DAPPlatformInstallCommands(),
        installHint: String? = nil,
        defaultLaunchArgs: [String: Any] = [:]
    ) {
        self.languageId = languageId
        self.adapterName = adapterName
        self.fileExtensions = fileExtensions
        self.adapterType = adapterType
        self.candidates = candidates
        self.verifyCommand = verifyCommand
        self.minimumVersion = minimumVersion
        self.launchKind = launchKind
        self.promptFields = promptFields
        self.installCommands = installCommands
        self.installHint = installHint
        self.launchArgsJSON = (try? JSONSerialization.data(withJSONObject: defaultLaunchArgs))
            ?? Data("{}".utf8)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(languageId, forKey: .languageId)
        try c.encode(adapterName, forKey: .adapterName)
        try c.encode(fileExtensions, forKey: .fileExtensions)
        try c.encode(adapterType, forKey: .adapterType)
        try c.encode(candidates, forKey: .candidates)
        try c.encodeIfPresent(verifyCommand, forKey: .verifyCommand)
        try c.encodeIfPresent(minimumVersion, forKey: .minimumVersion)
        try c.encode(launchKind, forKey: .launchKind)
        try c.encode(promptFields, forKey: .promptFields)
        try c.encode(installCommands, forKey: .installCommands)
        try c.encodeIfPresent(installHint, forKey: .installHint)
        // launchArgs round-trip not needed for persistence (catalog is
        // read-only); encode an empty placeholder for completeness.
        try c.encode([String: String](), forKey: .launchArgs)
    }
}

/// Thin wrapper to decode arbitrary JSON values without requiring a
/// custom union type. Used only for `launchArgs` — the rest of the catalog
/// is strictly typed.
private struct AnyDecodable: Decodable {
    let value: Any

    init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let b = try? c.decode(Bool.self) { value = b; return }
        if let i = try? c.decode(Int.self) { value = i; return }
        if let d = try? c.decode(Double.self) { value = d; return }
        if let s = try? c.decode(String.self) { value = s; return }
        if let arr = try? c.decode([AnyDecodable].self) { value = arr.map(\.value); return }
        if let dict = try? c.decode([String: AnyDecodable].self) {
            value = dict.mapValues(\.value); return
        }
        if c.decodeNil() { value = NSNull(); return }
        throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported JSON value")
    }
}

// MARK: - Resolved adapter

/// A resolved launch recipe: absolute path + args the caller should hand
/// to `DebugAdapterConfig`. Produced by `DAPAdapterCatalog.resolve(for:)`
/// when at least one candidate exists on disk.
public struct ResolvedDAPAdapter: Sendable, Equatable {
    public let languageId: String
    public let adapterName: String
    public let adapterPath: String
    public let adapterArgs: [String]

    public init(languageId: String, adapterName: String, adapterPath: String, adapterArgs: [String]) {
        self.languageId = languageId
        self.adapterName = adapterName
        self.adapterPath = adapterPath
        self.adapterArgs = adapterArgs
    }
}

// MARK: - Catalog

public final class DAPAdapterCatalog: Sendable {
    private static let homePlaceholder = "$HOME"

    private let configs: [DAPLanguageConfig]
    private let extensionMap: [String: DAPLanguageConfig]
    private let languageIdMap: [String: DAPLanguageConfig]

    public init(configs: [DAPLanguageConfig]? = nil) {
        let c = configs ?? Self.defaultConfigs()
        self.configs = c

        var byExt: [String: DAPLanguageConfig] = [:]
        var byId: [String: DAPLanguageConfig] = [:]
        for cfg in c {
            byId[cfg.languageId] = cfg
            for ext in cfg.fileExtensions {
                byExt[ext.lowercased()] = cfg
            }
        }
        self.extensionMap = byExt
        self.languageIdMap = byId
    }

    /// Shared instance backed by the bundled catalog JSON.
    public static let shared = DAPAdapterCatalog()

    public var allConfigs: [DAPLanguageConfig] { configs }

    public func config(forExtension ext: String) -> DAPLanguageConfig? {
        extensionMap[ext.lowercased()]
    }

    public func config(forLanguageId languageId: String) -> DAPLanguageConfig? {
        languageIdMap[languageId.lowercased()]
    }

    /// Try each candidate until one exists on disk. Returns `nil` if the
    /// adapter appears uninstalled for this language — caller should surface
    /// the install sheet.
    public func resolve(forExtension ext: String) -> ResolvedDAPAdapter? {
        resolve(config: config(forExtension: ext))
    }

    public func resolve(forLanguageId languageId: String) -> ResolvedDAPAdapter? {
        resolve(config: config(forLanguageId: languageId))
    }

    private func resolve(config: DAPLanguageConfig?) -> ResolvedDAPAdapter? {
        guard let config else { return nil }
        for candidate in config.candidates {
            let expanded = Self.expand(candidate.path)
            guard FileManager.default.fileExists(atPath: expanded) else { continue }
            let runtimePath = candidate.runtime.flatMap(Self.resolveRuntime(name:))
            if let runtimePath {
                // path is a script, spawn via the runtime binary
                let args = [expanded] + candidate.binaryArgs + candidate.moduleArgs
                return ResolvedDAPAdapter(
                    languageId: config.languageId,
                    adapterName: config.adapterName,
                    adapterPath: runtimePath,
                    adapterArgs: args
                )
            }
            let args = candidate.moduleArgs + candidate.binaryArgs
            return ResolvedDAPAdapter(
                languageId: config.languageId,
                adapterName: config.adapterName,
                adapterPath: expanded,
                adapterArgs: args
            )
        }
        return nil
    }

    /// Which languages have at least one resolvable adapter right now. Used
    /// by the environment pane ("Debug support: Python, Node, Go").
    public func availableLanguages() -> [String] {
        var result: [String] = []
        for cfg in configs where resolve(forLanguageId: cfg.languageId) != nil {
            result.append(cfg.languageId)
        }
        return result
    }

    // MARK: - Loading

    static func defaultConfigs() -> [DAPLanguageConfig] {
        guard let url = BurinCoreResources.bundle.url(forResource: "dap-servers", withExtension: "json") else {
            return []
        }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode([DAPLanguageConfig].self, from: data)
        } catch {
            assertionFailure("Failed to load dap-servers.json: \(error)")
            return []
        }
    }

    static func expand(_ raw: String) -> String {
        raw.replacingOccurrences(of: homePlaceholder, with: BurinPlatformPaths.homeDirectory)
    }

    /// Resolve a runtime name (`node`, `python3`) via a small PATH search.
    /// Used for script-based adapters (js-debug's dapDebugServer.js).
    static func resolveRuntime(name: String) -> String? {
        ExecutableResolver.resolve(name)
    }
}
