import XCTest
import BurinCore
@testable import BurinApp
import AcceptanceSupport

@MainActor
final class ThemeAndProfilePersistenceTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var importedThemesDir: String!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "ThemeAndProfilePersistenceTests-\(UUID().uuidString)"
        defaults = TestUserDefaults.suite(suiteName)!
        importedThemesDir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("BurinThemesTests-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        defaults = nil
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        suiteName = nil
        if let dir = importedThemesDir {
            try? FileManager.default.removeItem(atPath: dir)
        }
        importedThemesDir = nil
        try await super.tearDown()
    }

    private func makeManager() -> ThemeManager {
        ThemeManager(defaults: defaults, importedThemesDirectory: importedThemesDir)
    }

    func testGeneratedThemeSelectionDefaultsAndPersists() {
        let manager = makeManager()
        XCTAssertEqual(manager.themePack, .defaultPack)
        XCTAssertEqual(manager.colorScheme, .defaultScheme)

        manager.themePack = .heritageViolet
        manager.colorScheme = .light

        let reloaded = makeManager()
        XCTAssertEqual(reloaded.themePack, .heritageViolet)
        XCTAssertEqual(reloaded.colorScheme, .light)
    }

    func testBuiltInEditorColorsComeFromGeneratedThemeRoles() {
        let manager = makeManager()
        manager.themePack = .cornflowerGarden
        manager.colorScheme = .dark

        XCTAssertEqual(ThemeManager.colorToHex(manager.colors.editorBackground), "#0B1020")
        XCTAssertEqual(ThemeManager.colorToHex(manager.colors.panelAccent), "#6495ED")
        XCTAssertEqual(ThemeManager.colorToHex(manager.colors.syntaxString), "#78BFA3")

        manager.themePack = .heritageViolet
        XCTAssertEqual(ThemeManager.colorToHex(manager.colors.panelAccent), "#B794F6")
    }

    func testSavedThemeIsActiveAtLaunch() {
        defaults.set(BurinThemePack.heritageViolet.rawValue, forKey: ThemePreferenceKeys.pack)
        defaults.set(BurinColorScheme.dark.rawValue, forKey: ThemePreferenceKeys.colorScheme)
        let store = ActiveThemeStore()

        _ = ThemeManager(defaults: defaults, store: store, importedThemesDirectory: importedThemesDir)

        XCTAssertEqual(store.theme, ActiveTheme(pack: .heritageViolet, scheme: .dark))
    }

    func testThemeManagerLoadsValidExtensionThemeFile() throws {
        let tempPath = (NSTemporaryDirectory() as NSString).appendingPathComponent("BurinTheme-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(atPath: tempPath) }

        let json = """
        {
          "name": "Test Theme",
          "isDark": true,
          "editorBackground": "#101820",
          "editorForeground": "#F0F4F8",
          "panelAccent": "#7C4DFF"
        }
        """
        try json.write(toFile: tempPath, atomically: true, encoding: .utf8)

        let manager = makeManager()
        XCTAssertTrue(manager.loadExtensionTheme(id: "test.theme", from: tempPath))

        manager.selectExtensionTheme("test.theme")
        XCTAssertEqual(manager.selectedExtensionThemeId, "test.theme")
        XCTAssertTrue(manager.availableExtensionThemeIds.contains("test.theme"))
        let record = manager.loadedThemeRecords.first { $0.id == "test.theme" }
        XCTAssertEqual(record?.displayName, "Test Theme")
        XCTAssertEqual(record?.isDark, true)
    }

    func testThemeManagerRejectsInvalidExtensionThemeFile() throws {
        let tempPath = (NSTemporaryDirectory() as NSString).appendingPathComponent("BurinBadTheme-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(atPath: tempPath) }

        try "{ not valid json }".write(toFile: tempPath, atomically: true, encoding: .utf8)

        let manager = makeManager()
        XCTAssertFalse(manager.loadExtensionTheme(id: "bad.theme", from: tempPath))
        XCTAssertFalse(manager.availableExtensionThemeIds.contains("bad.theme"))
    }

    // MARK: - Theme import / export

    func testImportThemePersistsFileAndRegistersTheme() throws {
        let sourcePath = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("BurinImport-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(atPath: sourcePath) }

        let json = """
        {
          "id": "com.example.solar",
          "name": "Solar",
          "author": "Jane Smith",
          "description": "A warm solar palette",
          "version": "1.0.0",
          "isDark": false,
          "editorBackground": "#FDF6E3",
          "panelAccent": "#268BD2"
        }
        """
        try json.write(toFile: sourcePath, atomically: true, encoding: .utf8)

        let manager = makeManager()
        let id = try manager.importTheme(from: URL(fileURLWithPath: sourcePath))
        XCTAssertEqual(id, "com.example.solar")

        // Theme is registered and showing the right metadata.
        let record = manager.loadedThemeRecords.first { $0.id == id }
        XCTAssertEqual(record?.displayName, "Solar")
        XCTAssertEqual(record?.isDark, false)
        if case .imported(let filePath)? = record?.source {
            XCTAssertTrue(FileManager.default.fileExists(atPath: filePath))
            XCTAssertTrue(filePath.hasPrefix(importedThemesDir))
        } else {
            XCTFail("Imported theme should report an imported source")
        }

        // A fresh ThemeManager scanning the same directory should see the theme.
        let reloaded = makeManager()
        XCTAssertTrue(reloaded.availableExtensionThemeIds.contains(id))
        XCTAssertEqual(
            reloaded.loadedThemeRecords.first { $0.id == id }?.displayName,
            "Solar"
        )
    }

    func testImportThemeFallsBackToFilenameWhenJSONHasNoID() throws {
        let sourcePath = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("MyCoolTheme-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(atPath: sourcePath) }
        try "{\"name\": \"Anon\", \"isDark\": true}".write(
            toFile: sourcePath,
            atomically: true,
            encoding: .utf8
        )

        let manager = makeManager()
        let id = try manager.importTheme(from: URL(fileURLWithPath: sourcePath))
        XCTAssertTrue(id.hasPrefix("MyCoolTheme-"))
        XCTAssertEqual(ThemeManager.sanitizedThemeID(id), id)
    }

    func testImportThemeRejectsInvalidJSON() throws {
        let sourcePath = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("BurinBadImport-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(atPath: sourcePath) }
        try "{ not valid }".write(toFile: sourcePath, atomically: true, encoding: .utf8)

        let manager = makeManager()
        XCTAssertThrowsError(try manager.importTheme(from: URL(fileURLWithPath: sourcePath))) { error in
            guard let ioError = error as? ThemeIOError,
                  case .decodeFailed = ioError else {
                XCTFail("Expected decodeFailed, got \(error)")
                return
            }
        }
        XCTAssertTrue(manager.importedThemeRecords.isEmpty)
    }

    func testImportThemeAvoidsIDCollisionsWithSuffix() throws {
        let firstPath = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("BurinFirst-\(UUID().uuidString).json")
        let secondPath = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("BurinSecond-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(atPath: firstPath)
            try? FileManager.default.removeItem(atPath: secondPath)
        }
        let json = "{\"id\": \"com.example.dup\", \"name\": \"Dup\", \"isDark\": true}"
        try json.write(toFile: firstPath, atomically: true, encoding: .utf8)
        try json.write(toFile: secondPath, atomically: true, encoding: .utf8)

        let manager = makeManager()
        let firstID = try manager.importTheme(from: URL(fileURLWithPath: firstPath))
        let secondID = try manager.importTheme(from: URL(fileURLWithPath: secondPath))
        XCTAssertEqual(firstID, "com.example.dup")
        XCTAssertEqual(secondID, "com.example.dup-2")
    }

    func testRemoveImportedThemeDeletesPersistedFile() throws {
        let sourcePath = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("BurinDelete-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(atPath: sourcePath) }
        try "{\"id\": \"to.remove\", \"name\": \"X\"}".write(
            toFile: sourcePath,
            atomically: true,
            encoding: .utf8
        )

        let manager = makeManager()
        let id = try manager.importTheme(from: URL(fileURLWithPath: sourcePath))
        let persistedPath = (importedThemesDir as NSString).appendingPathComponent("\(id).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: persistedPath))

        manager.selectExtensionTheme(id)
        manager.unloadExtensionTheme(id: id)

        XCTAssertFalse(FileManager.default.fileExists(atPath: persistedPath))
        XCTAssertNil(manager.selectedExtensionThemeId)
        XCTAssertFalse(manager.availableExtensionThemeIds.contains(id))
    }

    func testExportCurrentThemeWritesJSONForBuiltInDarkTheme() throws {
        let manager = makeManager()
        manager.colorScheme = .dark
        manager.selectExtensionTheme(nil)

        let outURL = URL(fileURLWithPath:
            (NSTemporaryDirectory() as NSString)
                .appendingPathComponent("BurinExport-\(UUID().uuidString).json")
        )
        defer { try? FileManager.default.removeItem(at: outURL) }

        try manager.exportCurrentTheme(to: outURL)

        let data = try Data(contentsOf: outURL)
        let themeFile = try JSONDecoder().decode(ExtensionThemeFile.self, from: data)
        XCTAssertEqual(themeFile.isDark, true)
        XCTAssertEqual(themeFile.name, "Cornflower Garden Dark")
        XCTAssertNotNil(themeFile.editorBackground)
        XCTAssertNotNil(themeFile.syntaxKeyword)
        // Hex color strings are #RRGGBB.
        XCTAssertEqual(themeFile.editorBackground?.first, "#")
        XCTAssertEqual(themeFile.editorBackground?.count, 7)
    }

    func testExportRoundTripPreservesColors() throws {
        let manager = makeManager()
        manager.colorScheme = .dark
        manager.selectExtensionTheme(nil)

        let outURL = URL(fileURLWithPath:
            (NSTemporaryDirectory() as NSString)
                .appendingPathComponent("BurinExportRoundTrip-\(UUID().uuidString).json")
        )
        defer { try? FileManager.default.removeItem(at: outURL) }

        try manager.exportCurrentTheme(
            to: outURL,
            metadata: ThemeExportMetadata(id: "com.example.exported", name: "Exported")
        )

        let imported = try manager.importTheme(from: outURL)
        XCTAssertEqual(imported, "com.example.exported")

        let exportedRecord = manager.loadedThemeRecords.first { $0.id == imported }
        XCTAssertNotNil(exportedRecord)
        XCTAssertEqual(exportedRecord?.displayName, "Exported")
        XCTAssertEqual(exportedRecord?.isDark, true)

        // Compare a representative subset of hex round-trip values to make sure
        // the colors survived encoding into hex and back through parseColor.
        let originalDark = ThemeColors.builtIn(pack: .cornflowerGarden, scheme: .dark)
        let importedColors = exportedRecord!.colors
        XCTAssertEqual(
            ThemeManager.colorToHex(importedColors.editorBackground),
            ThemeManager.colorToHex(originalDark.editorBackground)
        )
        XCTAssertEqual(
            ThemeManager.colorToHex(importedColors.syntaxKeyword),
            ThemeManager.colorToHex(originalDark.syntaxKeyword)
        )
        XCTAssertEqual(
            ThemeManager.colorToHex(importedColors.panelAccent),
            ThemeManager.colorToHex(originalDark.panelAccent)
        )
    }

    func testSanitizedThemeIDStripsPathSeparatorsAndCollapsesDashes() {
        XCTAssertEqual(ThemeManager.sanitizedThemeID("Hello World"), "Hello-World")
        XCTAssertEqual(ThemeManager.sanitizedThemeID("../etc/passwd"), "etc-passwd")
        XCTAssertEqual(ThemeManager.sanitizedThemeID("com.example.theme"), "com.example.theme")
        XCTAssertEqual(ThemeManager.sanitizedThemeID("   spaces   "), "spaces")
        XCTAssertNil(ThemeManager.sanitizedThemeID(""))
        XCTAssertNil(ThemeManager.sanitizedThemeID("///"))
    }

    func testEditorFeatureSettingsPersistChoicesAndDefaults() {
        let settings = EditorFeatureSettings(defaults: defaults)
        XCTAssertFalse(settings.isEnabled(.minimap))
        XCTAssertTrue(settings.isEnabled(.runConfigurations))
        settings.setEnabled(.minimap, true)
        settings.setEnabled(.runConfigurations, false)

        let reloaded = EditorFeatureSettings(defaults: defaults)
        XCTAssertTrue(reloaded.isEnabled(.minimap))
        XCTAssertFalse(reloaded.isEnabled(.runConfigurations))
    }

    func testLayoutPreferenceSaveAndLoadPersistsValues() {
        var pref = LayoutPreference()
        pref.fileTreeWidth = 333
        pref.llmPanelWidth = 444
        pref.terminalHeight = 222
        pref.showTerminal = false
        pref.showLLMPanel = true
        pref.debugSidebarPosition = .left
        pref.save(defaults: defaults)

        let loaded = LayoutPreference.load(defaults: defaults)
        XCTAssertEqual(loaded.fileTreeWidth, 333)
        XCTAssertEqual(loaded.llmPanelWidth, 444)
        XCTAssertEqual(loaded.terminalHeight, 222)
        XCTAssertFalse(loaded.showTerminal)
        XCTAssertTrue(loaded.showLLMPanel)
        XCTAssertEqual(loaded.debugSidebarPosition, .left)
    }
}
