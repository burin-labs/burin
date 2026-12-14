//
//  ExtensionThemeFileTests.swift
//  burin
//
//  Coverage for the theme JSON model retained after the legacy extension
//  manifest was replaced by the unified Contribution model. (The former
//  ExtensionManifest / CapabilityDeclaration tests were removed with the type.)
//

import XCTest

@testable import BurinCore

final class ExtensionThemeFileTests: XCTestCase {
    private let decoder = JSONDecoder()

    func testThemeFileParsing() throws {
        let json = """
        {
            "isDark": true,
            "editorBackground": "#1E1E2E",
            "editorForeground": "#CDD6F4",
            "syntaxKeyword": "#CBA6F7",
            "syntaxString": "#A6E3A1"
        }
        """
        let themeFile = try decoder.decode(ExtensionThemeFile.self, from: json.data(using: .utf8)!)
        XCTAssertEqual(themeFile.isDark, true)
        XCTAssertEqual(themeFile.editorBackground, "#1E1E2E")
        XCTAssertEqual(themeFile.editorForeground, "#CDD6F4")
        XCTAssertEqual(themeFile.syntaxKeyword, "#CBA6F7")
        XCTAssertEqual(themeFile.syntaxString, "#A6E3A1")
        XCTAssertNil(themeFile.editorCursor)
        XCTAssertNil(themeFile.panelBackground)
    }

    func testThemeFileMinimal() throws {
        let json = "{}"
        let themeFile = try decoder.decode(ExtensionThemeFile.self, from: json.data(using: .utf8)!)
        XCTAssertNil(themeFile.isDark)
        XCTAssertNil(themeFile.editorBackground)
        XCTAssertNil(themeFile.id)
        XCTAssertNil(themeFile.name)
        XCTAssertNil(themeFile.author)
    }

    func testThemeFileMetadataFields() throws {
        let json = """
        {
            "id": "com.example.solar",
            "name": "Solar",
            "author": "Jane Smith",
            "description": "A warm solar palette",
            "version": "1.0.0",
            "isDark": false,
            "editorBackground": "#FDF6E3"
        }
        """
        let themeFile = try decoder.decode(ExtensionThemeFile.self, from: json.data(using: .utf8)!)
        XCTAssertEqual(themeFile.id, "com.example.solar")
        XCTAssertEqual(themeFile.name, "Solar")
        XCTAssertEqual(themeFile.author, "Jane Smith")
        XCTAssertEqual(themeFile.description, "A warm solar palette")
        XCTAssertEqual(themeFile.version, "1.0.0")
        XCTAssertEqual(themeFile.isDark, false)
        XCTAssertEqual(themeFile.editorBackground, "#FDF6E3")
    }
}
