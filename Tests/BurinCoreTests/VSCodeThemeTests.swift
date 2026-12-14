import XCTest
@testable import BurinCore

final class VSCodeThemeTests: XCTestCase {

    func testTranslateMapsCoreColors() {
        let theme = VSCodeThemeFile(
            name: "Test",
            type: "dark",
            colors: [
                "editor.background": "#1e1e1e",
                "editor.foreground": "#cccccc",
                "editor.selectionBackground": "#264f78",
                "editorCursor.foreground": "#aeafad",
                "editorLineNumber.foreground": "#858585",
                "sideBar.background": "#252526",
                "sideBar.foreground": "#cccccc",
                "panel.border": "#414141",
                "focusBorder": "#007fd4"
            ],
            tokenColors: [
                TokenColorEntry(scope: .single("comment"), settings: TokenSettings(foreground: "#608b4e")),
                TokenColorEntry(scope: .single("keyword"), settings: TokenSettings(foreground: "#c586c0")),
                TokenColorEntry(scope: .multi(["string", "string.quoted"]), settings: TokenSettings(foreground: "#ce9178")),
                TokenColorEntry(scope: .single("constant.numeric"), settings: TokenSettings(foreground: "#b5cea8")),
                TokenColorEntry(scope: .single("entity.name.type"), settings: TokenSettings(foreground: "#4ec9b0")),
                TokenColorEntry(scope: .single("entity.name.function"), settings: TokenSettings(foreground: "#dcdcaa"))
            ]
        )
        let translated = VSCodeThemeImporter.translate(theme, idOverride: "test")
        XCTAssertEqual(translated.file.editorBackground, "#1e1e1e")
        XCTAssertEqual(translated.file.editorForeground, "#cccccc")
        XCTAssertEqual(translated.file.editorSelection, "#264f78")
        XCTAssertEqual(translated.file.editorCursor, "#aeafad")
        XCTAssertEqual(translated.file.editorLineNumber, "#858585")
        XCTAssertEqual(translated.file.panelBackground, "#252526")
        XCTAssertEqual(translated.file.panelForeground, "#cccccc")
        XCTAssertEqual(translated.file.panelBorder, "#414141")
        XCTAssertEqual(translated.file.panelAccent, "#007fd4")
        XCTAssertEqual(translated.file.syntaxComment, "#608b4e")
        XCTAssertEqual(translated.file.syntaxKeyword, "#c586c0")
        XCTAssertEqual(translated.file.syntaxString, "#ce9178")
        XCTAssertEqual(translated.file.syntaxNumber, "#b5cea8")
        XCTAssertEqual(translated.file.syntaxType, "#4ec9b0")
        XCTAssertEqual(translated.file.syntaxFunction, "#dcdcaa")
        XCTAssertEqual(translated.file.isDark, true)
        XCTAssertEqual(translated.file.id, "test")
    }

    func testTranslateLightThemeFlipsIsDark() {
        let theme = VSCodeThemeFile(name: "Light", type: "light", colors: ["editor.background": "#ffffff"])
        let translated = VSCodeThemeImporter.translate(theme)
        XCTAssertEqual(translated.file.isDark, false)
    }

    func testUnknownColorKeysReturnedForCallerWarnings() {
        let theme = VSCodeThemeFile(
            name: "Mystery",
            colors: [
                "editor.background": "#000000",
                "totally.invented.key": "#abcdef",
                "another.invented": "#123456"
            ]
        )
        let translated = VSCodeThemeImporter.translate(theme)
        XCTAssertTrue(translated.unknownColorKeys.contains("totally.invented.key"))
        XCTAssertTrue(translated.unknownColorKeys.contains("another.invented"))
        XCTAssertFalse(translated.unknownColorKeys.contains("editor.background"))
    }

    func testDecodeFromBundledJSON() throws {
        guard let directory = BundledThemes.themeDirectory() else {
            XCTFail("Expected bundled themes directory in BurinCore resource bundle")
            return
        }
        let path = (directory as NSString).appendingPathComponent("tokyo-night.json")
        let result = try VSCodeThemeImporter.load(from: path, idOverride: "tokyo-night")
        XCTAssertEqual(result.file.name, "Tokyo Night")
        XCTAssertEqual(result.file.id, "tokyo-night")
        XCTAssertEqual(result.file.editorBackground, "#1a1b26")
        XCTAssertNotNil(result.file.syntaxKeyword)
    }

    func testBundledThemesLoadAllFiveCommunityThemes() {
        let themes = BundledThemes.load()
        let ids = Set(themes.map(\.id))
        for expected in ["tokyo-night", "solarized-dark", "nord", "catppuccin-mocha", "github-dark"] {
            XCTAssertTrue(ids.contains(expected), "Missing bundled theme: \(expected)")
        }
    }
}
