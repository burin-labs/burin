//
//  ThemeManager.swift
//  burin
//
//  Manages application theme, colors, and appearance settings
//

import Foundation
import BurinCore
import SwiftUI
import Combine
import os

private let themeManagerLogger = Logger(subsystem: "com.burin.code", category: "ThemeManager")

/// Where a loaded theme record came from. Lives at file scope so SwiftLint's
/// nesting rule does not need a second level inside `ThemeManager`.
enum LoadedThemeSource: Equatable {
    /// Provided by an installed extension; the JSON lives inside the extension bundle.
    case `extension`
    /// Imported by the user; the JSON is persisted at `filePath` so it survives relaunch.
    case imported(filePath: String)
}

/// A registered theme — either bundled by an extension or imported by the user.
struct LoadedThemeRecord {
    let id: String
    let displayName: String
    let isDark: Bool
    let colors: ThemeColors
    let source: LoadedThemeSource
}

/// Errors surfaced when importing or exporting a theme.
enum ThemeIOError: LocalizedError, Equatable {
    case readFailed(String)
    case decodeFailed(String)
    case invalidThemeID
    case writeFailed(String)
    case encodeFailed(String)

    var errorDescription: String? {
        switch self {
        case .readFailed(let detail):
            return String(localized: "Could not read theme file: \(detail)")
        case .decodeFailed(let detail):
            return String(localized: "Theme file is not valid JSON: \(detail)")
        case .invalidThemeID:
            return String(localized: "Theme is missing a usable id (must be non-empty and contain no path separators).")
        case .writeFailed(let detail):
            return String(localized: "Could not write theme file: \(detail)")
        case .encodeFailed(let detail):
            return String(localized: "Could not encode theme: \(detail)")
        }
    }
}

@MainActor
class ThemeManager: ObservableObject {
    /// Singleton used by slash commands and views that don't have a parent
    /// owning a `ThemeManager`. Each top-level window observes this shared
    /// instance so `/theme <name>` applies everywhere.
    static let shared = ThemeManager(store: .shared)

    /// The UserDefaults instance used for persistence. Tests inject an
    /// isolated suite so parallel runs don't stomp on each other.
    private let userDefaults: UserDefaults

    /// Where `BurinColors` reads the theme chosen here.
    private let store: ActiveThemeStore

    /// What macOS is set to, for the System setting.
    @Published private(set) var systemScheme: BurinResolvedColorScheme {
        didSet { updateActiveTheme() }
    }

    private var systemAppearance: NSKeyValueObservation?

    @Published var colorScheme: BurinColorScheme {
        didSet {
            userDefaults.set(colorScheme.rawValue, forKey: ThemePreferenceKeys.colorScheme)
            updateActiveTheme()
            logAppearance("setting changed")
        }
    }

    @Published var themePack: BurinThemePack {
        didSet {
            userDefaults.set(themePack.rawValue, forKey: ThemePreferenceKeys.pack)
            updateActiveTheme()
        }
    }

    @Published var fontSizeAdjustment: Int = 0 {
        didSet {
            userDefaults.set(fontSizeAdjustment, forKey: "fontSizeAdjustment")
        }
    }

    @Published var editorFontSizeAdjustment: Int = 0 {
        didSet {
            userDefaults.set(editorFontSizeAdjustment, forKey: BurinFontScaleArea.editor.defaultsKey)
        }
    }

    @Published var agentTranscriptFontSizeAdjustment: Int = 0 {
        didSet {
            userDefaults.set(agentTranscriptFontSizeAdjustment, forKey: BurinFontScaleArea.agentTranscript.defaultsKey)
        }
    }

    @Published var editorFontFamily: String {
        didSet {
            userDefaults.set(editorFontFamily, forKey: "editorFontFamily")
        }
    }

    @Published var uiFontFamily: String {
        didSet {
            userDefaults.set(uiFontFamily, forKey: "uiFontFamily")
        }
    }

    /// List of monospaced font families available on the system.
    let availableMonospacedFonts: [String] = {
        let manager = NSFontManager.shared
        var fonts: Set<String> = []
        for family in manager.availableFontFamilies {
            if let members = manager.availableMembers(ofFontFamily: family),
               let first = members.first,
               let traits = first[3] as? UInt,
               (traits & UInt(NSFontTraitMask.fixedPitchFontMask.rawValue)) != 0 {
                fonts.insert(family)
            }
        }
        // Always include system monospaced and some well-known ones
        fonts.insert("SF Mono")
        fonts.insert("Menlo")
        fonts.insert("Monaco")
        return fonts.sorted()
    }()

    var editorNSFont: NSFont {
        if editorFontFamily == "System Monospaced" {
            return NSFont.monospacedSystemFont(ofSize: baseFontSize, weight: .regular)
        }
        return NSFont(name: editorFontFamily, size: baseFontSize)
            ?? NSFont.monospacedSystemFont(ofSize: baseFontSize, weight: .regular)
    }

    /// Currently selected extension theme ID, or nil for built-in themes
    @Published var selectedExtensionThemeId: String? {
        didSet {
            userDefaults.set(selectedExtensionThemeId, forKey: "burin_extensionThemeId")
            updateActiveTheme()
        }
    }

    /// Loaded themes (extension- or import-sourced) keyed by ID.
    private var loadedThemes: [String: LoadedThemeRecord] = [:] {
        didSet { updateActiveTheme() }
    }

    /// Override the default `~/.burin/themes` directory used for persisted imported themes.
    /// Tests inject a per-suite temporary directory.
    var importedThemesDirectoryOverride: String?

    /// Directory where imported themes are persisted across launches.
    var importedThemesDirectory: String {
        importedThemesDirectoryOverride ?? BurinPlatformPaths.burinFile("themes")
    }

    var colors: ThemeColors {
        selectedCustomTheme?.colors ?? builtInColors()
    }

    private var selectedCustomTheme: LoadedThemeRecord? {
        selectedExtensionThemeId.flatMap { loadedThemes[$0] }
    }

    /// Light or dark, decided once for every surface and window. A custom theme
    /// is one or the other, whatever the appearance setting says.
    var activeScheme: BurinResolvedColorScheme {
        if let custom = selectedCustomTheme { return custom.isDark ? .dark : .light }
        return resolve(colorScheme)
    }

    func resolve(_ setting: BurinColorScheme) -> BurinResolvedColorScheme {
        switch setting {
        case .light: .light
        case .dark: .dark
        case .system: systemScheme
        }
    }

    /// `systemScheme` is right only while nothing sets the app's own appearance,
    /// so "own" must always read "none".
    private func logAppearance(_ event: String) {
        let own = NSApplication.shared.appearance?.name.rawValue ?? "none"
        themeManagerLogger.notice("""
        Theme: \(event, privacy: .public); setting=\(self.colorScheme.rawValue, privacy: .public) \
        system=\(self.systemScheme.rawValue, privacy: .public) active=\(self.activeScheme.rawValue, privacy: .public) \
        own=\(own, privacy: .public)
        """)
    }

    private func updateActiveTheme() {
        store.theme = ActiveTheme(pack: themePack, scheme: activeScheme)
    }

    func builtInColors(for scheme: BurinResolvedColorScheme? = nil) -> ThemeColors {
        ThemeColors.builtIn(
            pack: themePack,
            scheme: scheme ?? activeScheme
        )
    }

    /// Load an extension/imported theme from a JSON file already on disk and register it under `id`.
    /// Accepts both the flat Burin schema (`editorBackground`/`syntaxKeyword`/...) and the
    /// VS Code theme schema (`colors`/`tokenColors`) — the file is auto-classified by the
    /// presence of the `colors` dictionary.
    @discardableResult
    func loadExtensionTheme(
        id: String,
        from filePath: String,
        displayName: String? = nil,
        source: LoadedThemeSource = .extension
    ) -> Bool {
        guard FileManager.default.fileExists(atPath: filePath) else { return false }
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: filePath))
        } catch {
            themeManagerLogger.error("Failed to read extension theme \(filePath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return false
        }

        let themeFile: ExtensionThemeFile
        if Self.looksLikeVSCodeTheme(data) {
            do {
                let translated = try VSCodeThemeImporter.decode(data, idOverride: id)
                themeFile = translated.file
            } catch {
                themeManagerLogger.error("Failed to decode VS Code theme \(filePath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
                return false
            }
        } else {
            do {
                themeFile = try JSONDecoder().decode(ExtensionThemeFile.self, from: data)
            } catch {
                themeManagerLogger.error("Failed to decode extension theme \(filePath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
                return false
            }
        }

        registerLoadedTheme(themeFile, id: id, displayNameOverride: displayName, source: source)
        return true
    }

    /// Heuristic — VS Code themes have a top-level `colors` dictionary, while
    /// the flat schema has fields like `editorBackground` at the root.
    private static func looksLikeVSCodeTheme(_ data: Data) -> Bool {
        struct Probe: Codable { let colors: [String: String]? }
        let probed = try? JSONDecoder().decode(Probe.self, from: data)
        return probed?.colors != nil
    }

    /// Pull every VS Code-format theme out of the BurinCore resource bundle and
    /// register it. Called automatically from `init`; tests can call it
    /// directly without touching the global bundle by passing a custom value.
    @discardableResult
    func loadBundledThemes(_ themes: [BundledTheme] = BundledThemes.load()) -> [String] {
        var loaded: [String] = []
        for theme in themes {
            registerLoadedTheme(
                theme.file,
                id: theme.id,
                displayNameOverride: theme.file.name,
                source: .extension
            )
            loaded.append(theme.id)
        }
        if !loaded.isEmpty {
            objectWillChange.send()
        }
        return loaded
    }

    private func registerLoadedTheme(
        _ themeFile: ExtensionThemeFile,
        id: String,
        displayNameOverride: String?,
        source: LoadedThemeSource
    ) {
        let isDark = themeFile.isDark ?? true
        let base = builtInColors(for: isDark ? .dark : .light)
        let colors = ThemeColors(
            editorBackground: Self.parseColor(themeFile.editorBackground) ?? base.editorBackground,
            editorForeground: Self.parseColor(themeFile.editorForeground) ?? base.editorForeground,
            editorLineNumber: Self.parseColor(themeFile.editorLineNumber) ?? base.editorLineNumber,
            editorCursor: Self.parseColor(themeFile.editorCursor) ?? base.editorCursor,
            editorSelection: Self.parseColor(themeFile.editorSelection) ?? base.editorSelection,
            panelBackground: Self.parseColor(themeFile.panelBackground) ?? base.panelBackground,
            panelForeground: Self.parseColor(themeFile.panelForeground) ?? base.panelForeground,
            panelBorder: Self.parseColor(themeFile.panelBorder) ?? base.panelBorder,
            panelAccent: Self.parseColor(themeFile.panelAccent) ?? base.panelAccent,
            syntaxKeyword: Self.parseColor(themeFile.syntaxKeyword) ?? base.syntaxKeyword,
            syntaxString: Self.parseColor(themeFile.syntaxString) ?? base.syntaxString,
            syntaxComment: Self.parseColor(themeFile.syntaxComment) ?? base.syntaxComment,
            syntaxNumber: Self.parseColor(themeFile.syntaxNumber) ?? base.syntaxNumber,
            syntaxType: Self.parseColor(themeFile.syntaxType) ?? base.syntaxType,
            syntaxFunction: Self.parseColor(themeFile.syntaxFunction) ?? base.syntaxFunction
        )
        let resolvedName = displayNameOverride ?? themeFile.name ?? id
        let record = LoadedThemeRecord(
            id: id,
            displayName: resolvedName,
            isDark: isDark,
            colors: colors,
            source: source
        )
        loadedThemes[id] = record
    }

    /// Remove a loaded theme. If it was an imported theme, also delete the persisted JSON file.
    func unloadExtensionTheme(id: String) {
        if let record = loadedThemes[id], case .imported(let filePath) = record.source {
            try? FileManager.default.removeItem(atPath: filePath)
        }
        objectWillChange.send()
        loadedThemes.removeValue(forKey: id)
        if selectedExtensionThemeId == id {
            selectedExtensionThemeId = nil
        }
    }

    /// Select an extension/imported theme by ID (pass nil to revert to built-in)
    func selectExtensionTheme(_ id: String?) {
        selectedExtensionThemeId = id
    }

    /// IDs of every loaded theme (extension- and import-sourced).
    var availableExtensionThemeIds: [String] {
        Array(loadedThemes.keys).sorted()
    }

    /// Records of every loaded theme, sorted by display name.
    var loadedThemeRecords: [LoadedThemeRecord] {
        loadedThemes.values.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    /// Records for user-imported themes only (theme files persisted under the imported themes directory).
    var importedThemeRecords: [LoadedThemeRecord] {
        loadedThemeRecords.filter {
            if case .imported = $0.source { return true } else { return false }
        }
    }

    // MARK: - Import / Export

    /// Snapshot the currently active theme (built-in or extension/imported) as an `ExtensionThemeFile`.
    /// `metadata` overrides id/name/author/description on the exported file. If a user theme is active,
    /// its existing display name and isDark flag flow through unless overridden.
    func currentThemeAsExtensionFile(metadata: ThemeExportMetadata = .init()) -> ExtensionThemeFile {
        let active = colors
        let activeIsDark: Bool
        let inferredName: String?
        if let id = selectedExtensionThemeId, let record = loadedThemes[id] {
            activeIsDark = record.isDark
            inferredName = record.displayName
        } else {
            switch colorScheme {
            case .light:
                activeIsDark = false
                inferredName = "\(themePack.displayName) Light"
            case .dark:
                activeIsDark = true
                inferredName = "\(themePack.displayName) Dark"
            case .system:
                let resolvedDark = activeScheme == .dark
                activeIsDark = resolvedDark
                inferredName = "\(themePack.displayName) \(resolvedDark ? "Dark" : "Light")"
            }
        }

        return ExtensionThemeFile(
            id: metadata.id ?? selectedExtensionThemeId,
            name: metadata.name ?? inferredName,
            author: metadata.author,
            description: metadata.description,
            version: metadata.version,
            isDark: activeIsDark,
            editorBackground: Self.colorToHex(active.editorBackground),
            editorForeground: Self.colorToHex(active.editorForeground),
            editorLineNumber: Self.colorToHex(active.editorLineNumber),
            editorCursor: Self.colorToHex(active.editorCursor),
            editorSelection: Self.colorToHex(active.editorSelection),
            panelBackground: Self.colorToHex(active.panelBackground),
            panelForeground: Self.colorToHex(active.panelForeground),
            panelBorder: Self.colorToHex(active.panelBorder),
            panelAccent: Self.colorToHex(active.panelAccent),
            syntaxKeyword: Self.colorToHex(active.syntaxKeyword),
            syntaxString: Self.colorToHex(active.syntaxString),
            syntaxComment: Self.colorToHex(active.syntaxComment),
            syntaxNumber: Self.colorToHex(active.syntaxNumber),
            syntaxType: Self.colorToHex(active.syntaxType),
            syntaxFunction: Self.colorToHex(active.syntaxFunction)
        )
    }

    /// Write the currently active theme as JSON to `destination`.
    func exportCurrentTheme(to destination: URL, metadata: ThemeExportMetadata = .init()) throws {
        let themeFile = currentThemeAsExtensionFile(metadata: metadata)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(themeFile)
        } catch {
            throw ThemeIOError.encodeFailed(error.localizedDescription)
        }
        do {
            try data.write(to: destination, options: .atomic)
        } catch {
            throw ThemeIOError.writeFailed(error.localizedDescription)
        }
    }

    /// Import a theme JSON file from disk. The file is copied into the imported-themes directory
    /// so it persists across launches. Accepts both Burin's flat schema and the VS Code
    /// theme format; the latter is translated on the fly and persisted as a flat-schema
    /// snapshot so reloads don't have to re-translate.
    /// Returns the registered theme ID.
    @discardableResult
    func importTheme(from sourceURL: URL) throws -> String {
        let data: Data
        do {
            data = try Data(contentsOf: sourceURL)
        } catch {
            throw ThemeIOError.readFailed(error.localizedDescription)
        }

        let themeFile: ExtensionThemeFile
        let suggestedID: String?
        if Self.looksLikeVSCodeTheme(data) {
            do {
                let translated = try VSCodeThemeImporter.decode(data, idOverride: nil)
                themeFile = translated.file
                suggestedID = themeFile.name.flatMap { Self.sanitizedThemeID($0.lowercased().replacingOccurrences(of: " ", with: "-")) }
            } catch let error as VSCodeThemeImportError {
                switch error {
                case .readFailed(let detail): throw ThemeIOError.readFailed(detail)
                case .decodeFailed(let detail): throw ThemeIOError.decodeFailed(detail)
                }
            }
        } else {
            do {
                themeFile = try JSONDecoder().decode(ExtensionThemeFile.self, from: data)
            } catch {
                throw ThemeIOError.decodeFailed(error.localizedDescription)
            }
            suggestedID = themeFile.id
        }

        let candidateID = suggestedID ?? sourceURL.deletingPathExtension().lastPathComponent
        let sanitized = Self.sanitizedThemeID(candidateID)
        guard let safeID = sanitized else {
            throw ThemeIOError.invalidThemeID
        }
        let id = uniqueImportedThemeID(safeID)

        let dir = importedThemesDirectory
        let fm = FileManager.default
        do {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        } catch {
            throw ThemeIOError.writeFailed(error.localizedDescription)
        }

        let destination = (dir as NSString).appendingPathComponent("\(id).json")
        if fm.fileExists(atPath: destination) {
            try? fm.removeItem(atPath: destination)
        }
        do {
            try data.write(to: URL(fileURLWithPath: destination), options: .atomic)
        } catch {
            throw ThemeIOError.writeFailed(error.localizedDescription)
        }

        registerLoadedTheme(
            themeFile,
            id: id,
            displayNameOverride: themeFile.name,
            source: .imported(filePath: destination)
        )
        // Ensure SwiftUI observers see the new theme appear in the list.
        objectWillChange.send()
        return id
    }

    /// Scan the imported-themes directory and register every theme JSON found.
    /// Called automatically at init and whenever the directory needs to be re-read.
    func reloadImportedThemes() {
        let fm = FileManager.default
        let dir = importedThemesDirectory
        guard fm.fileExists(atPath: dir) else { return }

        // Drop previously-loaded imported themes so a deleted file disappears.
        for (id, record) in loadedThemes {
            if case .imported = record.source {
                loadedThemes.removeValue(forKey: id)
            }
        }

        guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { return }
        for entry in entries.sorted() where entry.hasSuffix(".json") {
            let filePath = (dir as NSString).appendingPathComponent(entry)
            let id = (entry as NSString).deletingPathExtension
            _ = loadExtensionTheme(
                id: id,
                from: filePath,
                displayName: nil,
                source: .imported(filePath: filePath)
            )
        }
    }

    private func uniqueImportedThemeID(_ candidate: String) -> String {
        guard loadedThemes[candidate] != nil else { return candidate }
        var suffix = 2
        while loadedThemes["\(candidate)-\(suffix)"] != nil {
            suffix += 1
        }
        return "\(candidate)-\(suffix)"
    }

    /// Sanitize a candidate theme ID. Returns nil when nothing usable remains.
    static func sanitizedThemeID(_ candidate: String) -> String? {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Keep alphanumerics, dot, dash, underscore. Replace the rest with '-'.
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        let replaced = String(trimmed.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
        // Collapse runs of '-' and strip leading/trailing separators so path
        // traversal fragments like "../" cannot survive as leading dots.
        var collapsed = ""
        var lastWasDash = false
        for ch in replaced {
            if ch == "-" {
                if !lastWasDash { collapsed.append(ch) }
                lastWasDash = true
            } else {
                collapsed.append(ch)
                lastWasDash = false
            }
        }
        let final = collapsed.trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        return final.isEmpty ? nil : final
    }

    /// Parse a hex color string like "#RRGGBB" into a SwiftUI Color
    private static func parseColor(_ hex: String?) -> Color? {
        guard let hex, !hex.isEmpty else { return nil }
        let cleaned = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard cleaned.count == 6,
              let rgb = UInt64(cleaned, radix: 16) else { return nil }
        let r = Double((rgb >> 16) & 0xFF) / 255.0
        let g = Double((rgb >> 8) & 0xFF) / 255.0
        let b = Double(rgb & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }

    /// Encode a SwiftUI Color into "#RRGGBB" for the theme JSON. Uses sRGB so round-tripping
    /// through `parseColor` recovers the original byte values for the built-in themes (which are
    /// constructed via `Color(red:green:blue:)`, also sRGB on Apple platforms).
    static func colorToHex(_ color: Color) -> String {
        let nsColor = NSColor(color)
        let converted = nsColor.usingColorSpace(.sRGB) ?? nsColor
        let r = Int((converted.redComponent * 255.0).rounded())
        let g = Int((converted.greenComponent * 255.0).rounded())
        let b = Int((converted.blueComponent * 255.0).rounded())
        let clamp: (Int) -> Int = { max(0, min(255, $0)) }
        return String(format: "#%02X%02X%02X", clamp(r), clamp(g), clamp(b))
    }

    var baseFontSize: CGFloat {
        return 13 + CGFloat(editorFontSizeAdjustment)
    }

    func adjustAllFontScales(by delta: Int) {
        fontSizeAdjustment += delta
        editorFontSizeAdjustment += delta
        agentTranscriptFontSizeAdjustment += delta
    }

    func setAllFontScales(to adjustment: Int) {
        fontSizeAdjustment = adjustment
        editorFontSizeAdjustment = adjustment
        agentTranscriptFontSizeAdjustment = adjustment
    }

    func resetAllFontScales() {
        setAllFontScales(to: 0)
    }

    init(
        defaults: UserDefaults = .standard,
        store: ActiveThemeStore = ActiveThemeStore(),
        importedThemesDirectory: String? = nil,
        loadBundledThemesOnInit: Bool = true
    ) {
        self.userDefaults = defaults
        self.store = store
        self.systemScheme = BurinResolvedColorScheme(NSApplication.shared.effectiveAppearance)
        self.importedThemesDirectoryOverride = importedThemesDirectory
        self.colorScheme = defaults.string(forKey: ThemePreferenceKeys.colorScheme)
            .flatMap(BurinColorScheme.init(rawValue:)) ?? .defaultScheme
        self.themePack = defaults.string(forKey: ThemePreferenceKeys.pack)
            .flatMap(BurinThemePack.init(rawValue:)) ?? .defaultPack
        self.fontSizeAdjustment = defaults.integer(forKey: "fontSizeAdjustment")
        self.editorFontSizeAdjustment = BurinUIFontScale.integerAdjustment(for: .editor, defaults: defaults)
        self.agentTranscriptFontSizeAdjustment = BurinUIFontScale.integerAdjustment(
            for: .agentTranscript,
            defaults: defaults
        )
        self.editorFontFamily = defaults.string(forKey: "editorFontFamily") ?? "System Monospaced"
        self.uiFontFamily = defaults.string(forKey: "uiFontFamily") ?? "System Monospaced"
        self.selectedExtensionThemeId = defaults.string(forKey: "burin_extensionThemeId")
        if loadBundledThemesOnInit {
            loadBundledThemes()
        }
        // Pull persisted user-imported themes back into memory.
        reloadImportedThemes()
        updateActiveTheme()
        systemAppearance = NSApplication.shared.observe(\.effectiveAppearance) { [weak self] app, _ in
            MainActor.assumeIsolated {
                self?.systemScheme = BurinResolvedColorScheme(app.effectiveAppearance)
                self?.logAppearance("app appearance changed")
            }
        }
    }
}

/// Optional metadata supplied when exporting the active theme.
struct ThemeExportMetadata {
    var id: String?
    var name: String?
    var author: String?
    var description: String?
    var version: String?

    init(
        id: String? = nil,
        name: String? = nil,
        author: String? = nil,
        description: String? = nil,
        version: String? = nil
    ) {
        self.id = id
        self.name = name
        self.author = author
        self.description = description
        self.version = version
    }
}
