//
//  SettingsImporter.swift
//  burin
//
//  Detects installed code editors and imports basic settings (theme, font, tab size).
//  Reads the user's own config files — no proprietary data is copied.
//

import Foundation
import BurinCore
import os

private let settingsImporterLogger = Logger(subsystem: "com.burin.code", category: "SettingsImporter")

// MARK: - Detected editor

struct DetectedEditor: Identifiable {
    let id: String
    let name: String
    let icon: String
    let settingsPath: String
    var isAvailable: Bool

    static let allEditors: [DetectedEditor] = [
        DetectedEditor(
            id: "vscode",
            name: "VS Code",
            icon: "chevron.left.forwardslash.chevron.right",
            settingsPath: "~/Library/Application Support/Code/User/settings.json",
            isAvailable: false
        ),
        DetectedEditor(
            id: "cursor",
            name: "Cursor",
            icon: "cursorarrow.rays",
            settingsPath: "~/Library/Application Support/Cursor/User/settings.json",
            isAvailable: false
        ),
        DetectedEditor(
            id: "zed",
            name: "Zed",
            icon: "bolt.fill",
            settingsPath: "~/.config/zed/settings.json",
            isAvailable: false
        ),
        DetectedEditor(
            id: "jetbrains",
            name: "JetBrains",
            icon: "hammer.fill",
            settingsPath: "~/Library/Application Support/JetBrains",
            isAvailable: false
        ),
        DetectedEditor(
            id: "sublime",
            name: "Sublime Text",
            icon: "text.cursor",
            settingsPath: "~/Library/Application Support/Sublime Text/Packages/User/Preferences.sublime-settings",
            isAvailable: false
        )
    ]
}

// MARK: - Imported settings

struct ImportedSettings {
    var themePref: BurinColorScheme?
    var fontFamily: String?
    var fontSize: Int?
    var tabSize: Int?
    var usesSpaces: Bool?
    var sourceEditor: String?

    var isEmpty: Bool {
        themePref == nil && fontFamily == nil && fontSize == nil && tabSize == nil && usesSpaces == nil
    }

    var summary: [String] {
        var items: [String] = []
        if let theme = themePref { items.append("Theme: \(theme.displayName)") }
        if let font = fontFamily { items.append("Font: \(font)") }
        if let size = fontSize { items.append("Font size: \(size)pt") }
        if let tab = tabSize { items.append("Tab size: \(tab)") }
        if let spaces = usesSpaces { items.append(spaces ? "Indent: spaces" : "Indent: tabs") }
        return items
    }
}

// MARK: - Importer

@MainActor
class SettingsImporter {
    static let shared = SettingsImporter()

    func detectInstalledEditors() -> [DetectedEditor] {
        DetectedEditor.allEditors.map { editor in
            var detected = editor
            let expanded = NSString(string: editor.settingsPath).expandingTildeInPath
            detected.isAvailable = FileManager.default.fileExists(atPath: expanded)
            return detected
        }
    }

    func importSettings(from editorId: String) -> ImportedSettings {
        guard let editor = DetectedEditor.allEditors.first(where: { $0.id == editorId }) else {
            return ImportedSettings()
        }
        let path = editor.settingsPath
        switch editorId {
        case "vscode", "cursor": return importVSCodeStyle(path: path)
        case "zed": return importZed(path: path)
        case "jetbrains": return importJetBrains(basePath: path)
        case "sublime": return importSublime(path: path)
        default: return ImportedSettings()
        }
    }

    @MainActor
    func applySettings(_ settings: ImportedSettings, themeManager: ThemeManager) {
        if let theme = settings.themePref {
            themeManager.colorScheme = theme
        }
        if let font = settings.fontFamily {
            // Check if font is available on system
            let available = themeManager.availableMonospacedFonts
            if available.contains(font) {
                themeManager.editorFontFamily = font
            }
        }
        if let size = settings.fontSize {
            let clamped = max(8, min(32, size))
            themeManager.setAllFontScales(to: clamped - 13)
        }
        if let tabSize = settings.tabSize {
            let clamped = max(1, min(8, tabSize))
            FormatterService.shared.tabSize = clamped
        }
        if let spaces = settings.usesSpaces {
            FormatterService.shared.useSpacesForTabs = spaces
        }
    }

    // MARK: - VS Code / Cursor format

    private func importVSCodeStyle(path: String) -> ImportedSettings {
        let expanded = NSString(string: path).expandingTildeInPath
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: expanded))
        } catch {
            settingsImporterLogger.error("Failed to read VS Code-style settings from \(expanded, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return ImportedSettings()
        }
        guard let json = parseJSONC(data, sourcePath: expanded) else {
            return ImportedSettings()
        }

        var settings = ImportedSettings()
        settings.sourceEditor = path.contains("Cursor") ? "Cursor" : "VS Code"

        // Theme
        if let theme = json["workbench.colorTheme"] as? String {
            settings.themePref = inferBurinColorScheme(from: theme)
        }

        // Font
        if let font = json["editor.fontFamily"] as? String {
            // VS Code uses comma-separated font list; take the first
            let first = font.components(separatedBy: ",").first?
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
            settings.fontFamily = first
        }

        // Font size
        if let size = json["editor.fontSize"] as? Int {
            settings.fontSize = size
        } else if let size = json["editor.fontSize"] as? Double {
            settings.fontSize = Int(size)
        }

        // Tab size
        if let tab = json["editor.tabSize"] as? Int {
            settings.tabSize = tab
        }

        // Spaces vs tabs
        if let spaces = json["editor.insertSpaces"] as? Bool {
            settings.usesSpaces = spaces
        }

        return settings
    }

    // MARK: - Zed

    private func importZed(path: String) -> ImportedSettings {
        let path = NSString(string: path).expandingTildeInPath
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            settingsImporterLogger.error("Failed to read Zed settings from \(path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return ImportedSettings()
        }
        guard let json = parseJSONC(data, sourcePath: path) else {
            return ImportedSettings()
        }

        var settings = ImportedSettings()
        settings.sourceEditor = "Zed"

        // Theme
        if let theme = json["theme"] as? String {
            settings.themePref = inferBurinColorScheme(from: theme)
        } else if let themeObj = json["theme"] as? [String: Any],
                  let mode = themeObj["mode"] as? String {
            settings.themePref = mode == "dark" ? .dark : .light
        }

        // Font
        if let bufferFont = json["buffer_font_family"] as? String {
            settings.fontFamily = bufferFont
        }

        // Font size
        if let size = json["buffer_font_size"] as? Int {
            settings.fontSize = size
        } else if let size = json["buffer_font_size"] as? Double {
            settings.fontSize = Int(size)
        }

        // Tab size
        if let tab = json["tab_size"] as? Int {
            settings.tabSize = tab
        }

        // Hard tabs
        if let hardTabs = json["hard_tabs"] as? Bool {
            settings.usesSpaces = !hardTabs
        }

        return settings
    }

    // MARK: - JetBrains

    private func importJetBrains(basePath: String) -> ImportedSettings {
        let basePath = NSString(string: basePath).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: basePath) else { return ImportedSettings() }
        let contents: [String]
        do {
            contents = try FileManager.default.contentsOfDirectory(atPath: basePath)
        } catch {
            settingsImporterLogger.error("Failed to enumerate JetBrains settings at \(basePath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return ImportedSettings()
        }

        var settings = ImportedSettings()
        settings.sourceEditor = "JetBrains"

        for dir in contents.sorted().reversed() {
            let optionsPath = (basePath as NSString).appendingPathComponent(dir).appending("/options")
            parseJetBrainsOptions(optionsPath: optionsPath, settings: &settings)
            if !settings.isEmpty { break }
        }

        return settings
    }

    private func parseJetBrainsOptions(optionsPath: String, settings: inout ImportedSettings) {
        let editorPath = (optionsPath as NSString).appendingPathComponent("editor.xml")
        if let editorData = tryReadTextFile(at: editorPath) {
            settings.fontSize = extractXMLValue(from: editorData, element: "option", attribute: "FONT_SIZE").flatMap { Int($0) }
            settings.fontFamily = extractXMLValue(from: editorData, element: "option", attribute: "FONT_FAMILY")
        }
        let lafPath = (optionsPath as NSString).appendingPathComponent("laf.xml")
        if let lafData = tryReadTextFile(at: lafPath) {
            settings.themePref = (lafData.contains("Darcula") || lafData.contains("Dark")) ? .dark : .light
        }
        let codeStylePath = (optionsPath as NSString).appendingPathComponent("code.style.schemes.xml")
        if let codeData = tryReadTextFile(at: codeStylePath) {
            settings.tabSize = extractXMLValue(from: codeData, element: "option", attribute: "TAB_SIZE").flatMap { Int($0) }
        }
    }

    // MARK: - Sublime Text

    private func importSublime(path: String) -> ImportedSettings {
        let path = NSString(string: path).expandingTildeInPath
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            settingsImporterLogger.error("Failed to read Sublime settings from \(path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return ImportedSettings()
        }
        guard let json = parseJSONC(data, sourcePath: path) else {
            return ImportedSettings()
        }

        var settings = ImportedSettings()
        settings.sourceEditor = "Sublime Text"

        // Theme
        if let theme = json["color_scheme"] as? String {
            settings.themePref = inferBurinColorScheme(from: theme)
        }

        // Font
        if let font = json["font_face"] as? String {
            settings.fontFamily = font
        }

        // Font size
        if let size = json["font_size"] as? Int {
            settings.fontSize = size
        } else if let size = json["font_size"] as? Double {
            settings.fontSize = Int(size)
        }

        // Tab size
        if let tab = json["tab_size"] as? Int {
            settings.tabSize = tab
        }

        // Spaces
        if let spaces = json["translate_tabs_to_spaces"] as? Bool {
            settings.usesSpaces = spaces
        }

        return settings
    }

    // MARK: - Helpers

    /// Parse JSONC (JSON with comments) by stripping // and /* */ comments
    private func parseJSONC(_ data: Data, sourcePath: String) -> [String: Any]? {
        guard var text = String(data: data, encoding: .utf8) else { return nil }

        // Strip single-line comments (// ...)
        text = text.replacingOccurrences(
            of: #"//[^\n]*"#,
            with: "",
            options: .regularExpression
        )
        // Strip multi-line comments (/* ... */)
        text = text.replacingOccurrences(
            of: #"/\*[\s\S]*?\*/"#,
            with: "",
            options: .regularExpression
        )
        // Strip trailing commas before } or ]
        text = text.replacingOccurrences(
            of: #",\s*([}\]])"#,
            with: "$1",
            options: .regularExpression
        )

        guard let cleaned = text.data(using: .utf8) else { return nil }
        do {
            return try JSONSerialization.jsonObject(with: cleaned) as? [String: Any]
        } catch {
            settingsImporterLogger.error("Failed to parse JSONC settings from \(sourcePath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return nil
        }
    }

    /// Infer dark/light mode from a theme name string
    private func inferBurinColorScheme(from themeName: String) -> BurinColorScheme {
        let lower = themeName.lowercased()
        let darkKeywords = ["dark", "darcula", "monokai", "dracula", "one dark", "night", "nord", "gruvbox dark",
                            "solarized dark", "ayu dark", "material dark", "tomorrow night"]
        let lightKeywords = ["light", "solarized light", "quiet light", "ayu light", "github light",
                             "material light", "tomorrow"]

        for keyword in darkKeywords where lower.contains(keyword) {
            return .dark
        }
        for keyword in lightKeywords where lower.contains(keyword) {
            return .light
        }
        // Default assumption: most devs use dark themes
        return .dark
    }

    /// Extract a value from simple XML attribute pattern
    private func extractXMLValue(from xml: String, element: String, attribute: String) -> String? {
        // Look for patterns like: <option name="FONT_SIZE" value="14" />
        let pattern = #"<\#(element)\s+name="\#(attribute)"\s+value="([^"]+)""#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
              match.numberOfRanges > 1 else {
            return nil
        }
        let range = match.range(at: 1)
        guard let swiftRange = Range(range, in: xml) else { return nil }
        return String(xml[swiftRange])
    }

    private func tryReadTextFile(at path: String) -> String? {
        do {
            return try String(contentsOfFile: path, encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            settingsImporterLogger.error("Failed to read imported settings file \(path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return nil
        }
    }
}
