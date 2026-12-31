//
//  ThemePaletteBridge.swift
//  burin
//
//  Platform rendering for the Harn-generated theme-pack contract.
//

import AppKit
import BurinCore
import Observation
import SwiftUI

enum ThemePreferenceKeys {
    static let colorScheme = "burin_colorScheme"
    static let pack = "burin_themePack"
}

/// The theme pack and the light or dark version of it that is on screen.
struct ActiveTheme: Equatable, Sendable {
    var pack: BurinThemePack
    var scheme: BurinResolvedColorScheme

    var colors: BurinThemeColors { pack.colors(for: scheme) }
}

/// Holds the theme `ThemeManager` chose, for colors read outside the main
/// actor. A view that reads it is redrawn when it changes.
final class ActiveThemeStore: Observable, @unchecked Sendable {
    static let shared = ActiveThemeStore()

    private let registrar = ObservationRegistrar()
    private let box = MutexBox(initialState: ActiveTheme(pack: .defaultPack, scheme: .light))

    var theme: ActiveTheme {
        get {
            registrar.access(self, keyPath: \.theme)
            return box.withLock { $0 }
        }
        set {
            guard newValue != box.withLock({ $0 }) else { return }
            registrar.withMutation(of: self, keyPath: \.theme) { box.withLock { $0 = newValue } }
        }
    }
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
}

extension BurinResolvedColorScheme {
    init(_ appearance: NSAppearance) {
        self = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
    }

    var swiftUIColorScheme: ColorScheme { self == .dark ? .dark : .light }

    var appearance: NSAppearance? { NSAppearance(named: self == .dark ? .darkAqua : .aqua) }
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
