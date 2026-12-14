//
//  EnvironmentCatalog.swift
//  BurinCore
//
//  The developer tools Burin knows how to detect and install, read from the
//  one registry that owns them: `Resources/environment-tool-catalog.json`.
//
//  bc#8991: this list used to be declared in Swift, which made it reachable
//  only from a Swift host. The TUI host therefore served an empty catalog and
//  the agent could never learn that a test runner existed on the machine. The
//  facts now live in data, Swift reads them here, and the Harn projection is
//  generated from the same file, so neither surface carries a second list.
//
//  Install commands are per-OS — `PlatformInstallCommands.command(for:)`
//  picks the right one at runtime via `HostOS.current`.
//

import Foundation

// `BurinLogger`, not `os.Logger`: BurinCore compiles on Linux, where `os` does
// not exist, and this file is reached by the cross-platform Swift test job.
private let catalogLog = BurinLogger(subsystem: "com.burin.code", category: "environment-catalog")

public enum EnvironmentCatalog {
    /// Every tool in the registry, in the order the registry lists them.
    ///
    /// Empty only when the resource did not load, which is logged rather than
    /// silently treated as a host that knows no tools.
    public static let tools: [ToolDefinition] = loadTools()

    /// The registry's display name for a category, as both surfaces render it.
    public static func categoryDisplayName(_ category: ToolCategory) -> String {
        categoryDisplayNames[category.rawValue] ?? category.displayName
    }

    public static func definition(id: String) -> ToolDefinition? {
        tools.first { $0.id == id }
    }

    public static func definitions(in category: ToolCategory) -> [ToolDefinition] {
        tools.filter { $0.category == category }
    }

    // MARK: - Registry

    /// The decoded registry, or `nil` when the resource is missing or unreadable.
    private static let document: EnvironmentToolCatalogDocument? = loadDocument()

    private static let categoryDisplayNames: [String: String] = {
        var names: [String: String] = [:]
        for row in document?.categories ?? [] { names[row.id] = row.displayName }
        return names
    }()

    private static func loadDocument() -> EnvironmentToolCatalogDocument? {
        guard let url = BurinCoreResources.bundle.url(
            forResource: "environment-tool-catalog",
            withExtension: "json"
        ) else {
            catalogLog.error("environment-tool-catalog.json missing from BurinCore resources")
            return nil
        }
        do {
            return try JSONDecoder().decode(
                EnvironmentToolCatalogDocument.self,
                from: try Data(contentsOf: url)
            )
        } catch {
            catalogLog.error("environment-tool-catalog.json is unreadable: \(error)")
            return nil
        }
    }

    private static func loadTools() -> [ToolDefinition] {
        guard let document else { return [] }
        return document.tools.compactMap { row in
            guard let category = ToolCategory(rawValue: row.category) else {
                catalogLog.error("tool \(row.id) names unknown category \(row.category)")
                return nil
            }
            return ToolDefinition(
                id: row.id,
                displayName: row.displayName,
                category: category,
                checkCommand: row.checkCommand,
                versionRegex: row.versionRegex,
                installHint: row.installHint,
                installCommands: row.installCommands,
                docsURL: row.docsURL,
                binaryName: row.binaryName
            )
        }
    }
}

/// The registry's shape. Every field the Harn projection carries is decoded
/// here, so a field added to one reader and not the other fails the parity
/// test rather than going quiet.
struct EnvironmentToolCatalogDocument: Decodable {
    struct Category: Decodable {
        let id: String
        let displayName: String
    }

    struct Tool: Decodable {
        let id: String
        let displayName: String
        let category: String
        let checkCommand: String
        let versionRegex: String
        let installHint: String?
        let installCommands: PlatformInstallCommands
        let docsURL: String?
        let binaryName: String?
    }

    let schemaVersion: Int
    let categories: [Category]
    let tools: [Tool]
}
