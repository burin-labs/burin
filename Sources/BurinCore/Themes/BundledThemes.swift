//
//  BundledThemes.swift
//  BurinCore
//
//  Discovery for VS Code-format theme files shipped inside the BurinCore
//  resource bundle. Themes are decoded into Burin's flat `ExtensionThemeFile`
//  schema so the SwiftUI layer can register both bundled and user-imported
//  themes through a single code path.
//

import Foundation

public struct BundledTheme: Sendable {
    /// Stable identifier derived from the file basename (e.g. "tokyo-night").
    public let id: String
    /// Absolute path to the JSON file inside the bundle.
    public let filePath: String
    public let file: ExtensionThemeFile

    public init(id: String, filePath: String, file: ExtensionThemeFile) {
        self.id = id
        self.filePath = filePath
        self.file = file
    }
}

public enum BundledThemes {
    /// Subdirectory inside the BurinCore resource bundle that holds the
    /// bundled VS Code-format themes.
    public static let resourceSubdirectory = "themes"

    /// Resolve every JSON file in `Resources/themes/` and decode it. The
    /// return value is empty if the bundle does not contain the directory
    /// (e.g. tooling that builds against an older snapshot).
    public static func load(bundle: Bundle = BurinCoreResources.bundle) -> [BundledTheme] {
        guard let directory = themeDirectory(in: bundle) else { return [] }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: directory) else { return [] }
        var loaded: [BundledTheme] = []
        for entry in entries.sorted() where entry.hasSuffix(".json") {
            let filePath = (directory as NSString).appendingPathComponent(entry)
            let id = (entry as NSString).deletingPathExtension
            guard let (file, _) = try? VSCodeThemeImporter.load(from: filePath, idOverride: id) else {
                continue
            }
            loaded.append(BundledTheme(id: id, filePath: filePath, file: file))
        }
        return loaded
    }

    /// Path to the bundled themes directory, if present. Honors the
    /// `themes` subdirectory inside the BurinCore resource bundle.
    public static func themeDirectory(in bundle: Bundle = BurinCoreResources.bundle) -> String? {
        if let url = bundle.url(forResource: resourceSubdirectory, withExtension: nil) {
            return url.path
        }
        if let resources = bundle.resourceURL {
            let direct = resources.appendingPathComponent(resourceSubdirectory).path
            if FileManager.default.fileExists(atPath: direct) {
                return direct
            }
        }
        return nil
    }
}
