//
//  ThemePaletteBridge.swift
//  burin
//
//  Platform rendering for the Harn-generated theme-pack contract.
//

import AppKit
import BurinCore
import SwiftUI

enum ThemePreferenceKeys {
    static let colorScheme = "burin_colorScheme"
    static let pack = "burin_themePack"
}

extension BurinThemeColor {
    var swiftUIColor: Color {
        Color(
            red: Double(red) / 255,
            green: Double(green) / 255,
            blue: Double(blue) / 255
        )
    }

    /// AppKit projection for NSView-based editor and terminal chrome.
    var nsColor: NSColor {
        NSColor(
            srgbRed: Double(red) / 255,
            green: Double(green) / 255,
            blue: Double(blue) / 255,
            alpha: 1
        )
    }
}

extension BurinColorScheme {
    var displayName: String {
        rawValue.capitalized
    }

    var swiftUIColorScheme: ColorScheme? {
        switch self {
        case .light: .light
        case .dark: .dark
        case .system: nil
        }
    }

    func resolved(using appearance: NSAppearance = .currentDrawing()) -> BurinResolvedColorScheme {
        switch self {
        case .light:
            .light
        case .dark:
            .dark
        case .system:
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
        }
    }
}

struct ThemeColors {
    let editorBackground: Color
    let editorForeground: Color
    let editorLineNumber: Color
    let editorCursor: Color
    let editorSelection: Color

    let panelBackground: Color
    let panelForeground: Color
    let panelBorder: Color
    let panelAccent: Color

    let syntaxKeyword: Color
    let syntaxString: Color
    let syntaxComment: Color
    let syntaxNumber: Color
    let syntaxType: Color
    let syntaxFunction: Color

    static func builtIn(
        pack: BurinThemePack,
        scheme: BurinResolvedColorScheme
    ) -> ThemeColors {
        let palette = pack.colors(for: scheme)
        let roles = palette.roles
        return ThemeColors(
            editorBackground: roles.background.swiftUIColor,
            editorForeground: roles.text.swiftUIColor,
            editorLineNumber: roles.subtle.swiftUIColor,
            editorCursor: roles.accent.swiftUIColor,
            editorSelection: roles.selectedBackground.swiftUIColor,
            panelBackground: roles.surface.swiftUIColor,
            panelForeground: roles.text.swiftUIColor,
            panelBorder: Color(nsColor: BurinColors.boundaryNSColor(
                .panel, pack: pack, scheme: scheme
            )),
            panelAccent: roles.accent.swiftUIColor,
            syntaxKeyword: roles.accent.swiftUIColor,
            syntaxString: roles.success.swiftUIColor,
            syntaxComment: roles.subtle.swiftUIColor,
            syntaxNumber: roles.warning.swiftUIColor,
            syntaxType: roles.info.swiftUIColor,
            syntaxFunction: roles.code.swiftUIColor
        )
    }
}
