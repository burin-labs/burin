//
//  LSPExtensionConfigs.swift
//  burin
//
//  Bridges extension `editor.language` contributions into the LSP server
//  registry. A language contribution that declares an `lsp` server command
//  becomes an `LSPLanguageConfig`. Bare commands resolve across PATH and common
//  install dirs; relative paths resolve from the extension bundle, and absolute
//  paths use the user's installed toolchain directly.
//  Cross-platform (no UI/Combine) so CoreLSPManager can call it.
//

import Foundation

public enum LSPExtensionConfigs {
    /// Build LSP language configs from installed, enabled extensions whose
    /// `editor.language` contributions declare an `lsp` server command.
    public static func fromInstalled(
        _ installed: [InstalledExtension],
        pathEnv: String = ProcessInfo.processInfo.environment["PATH"] ?? "",
        home: String = BurinPlatformPaths.homeDirectory
    ) -> [LSPLanguageConfig] {
        var result: [LSPLanguageConfig] = []
        for ext in installed where ext.isEnabled {
            for contribution in ext.contributions(ofKind: ContributionKind.language) {
                guard let server = contribution.config["lsp"]?.stringValue, !server.isEmpty else {
                    continue
                }
                let extensions = (contribution.config["extensions"]?.stringArray ?? [])
                    .map { $0.hasPrefix(".") ? $0 : "." + $0 }
                guard !extensions.isEmpty else { continue }
                let languageId = contribution.config["languageId"]?.stringValue ?? contribution.id
                let arguments = contribution.config["lspArgs"]?.stringArray ?? []
                let candidates = candidatePaths(
                    for: server, extensionBasePath: ext.basePath, pathEnv: pathEnv, home: home)
                    .map { LSPServerCandidate($0) }
                result.append(
                    LSPLanguageConfig(
                        languageId: languageId,
                        serverName: server,
                        candidates: candidates,
                        arguments: arguments,
                        fileExtensions: extensions
                    ))
            }
        }
        return result
    }

    /// Resolve an explicit extension-bundled or absolute server path directly.
    /// Bare names search PATH and common install locations in order.
    static func candidatePaths(
        for command: String, extensionBasePath: String, pathEnv: String, home: String
    ) -> [String] {
        if (command as NSString).isAbsolutePath {
            return [(command as NSString).standardizingPath]
        }
        if command.contains("/") || command.contains("\\") {
            let bundleRoot = (extensionBasePath as NSString).standardizingPath
            let relativePath = command.replacingOccurrences(of: "\\", with: "/")
            let path = ((bundleRoot as NSString).appendingPathComponent(relativePath) as NSString).standardizingPath
            let rootPrefix = bundleRoot.hasSuffix("/") ? bundleRoot : bundleRoot + "/"
            return path.hasPrefix(rootPrefix) ? [path] : []
        }
        var dirs = pathEnv.split(separator: ":").map(String.init)
        dirs += [
            "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin",
            (home as NSString).appendingPathComponent(".cargo/bin"),
            (home as NSString).appendingPathComponent(".local/bin")
        ]
        var seen = Set<String>()
        var out: [String] = []
        for dir in dirs where !dir.isEmpty && (dir as NSString).isAbsolutePath {
            let path = (dir as NSString).appendingPathComponent(command)
            if seen.insert(path).inserted { out.append(path) }
        }
        return out
    }
}
