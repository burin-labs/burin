//
//  FontManager.swift
//  burin
//
//  Registers bundled fonts (e.g. JetBrains Mono Nerd Font) at process scope
//  and provides a convenience accessor for terminal font resolution.
//

import CoreText
import AppKit

@MainActor
class FontManager {
    static let shared = FontManager()
    static let nerdFontName = "JetBrainsMonoNFM-Regular"
    static let nerdFontBoldName = "JetBrainsMonoNFM-Bold"
    static let nerdFontDisplayName = "JetBrains Mono Nerd Font Mono"
    static let manropeFontName = "Manrope"

    private var registered = false

    static var bundledFontURLs: [URL] {
        BurinAppResources.bundle.urls(forResourcesWithExtension: "ttf", subdirectory: "Fonts") ?? []
    }

    func registerBundledFonts() {
        guard !registered else { return }
        registered = true
        // A font that is already installed on this Mac reports an error; the installed copy is used.
        for url in Self.bundledFontURLs {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }

    /// Returns true if the Nerd Font is available after registration.
    var isNerdFontAvailable: Bool {
        registerBundledFonts()
        return NSFont(name: Self.nerdFontName, size: 13) != nil
    }

    /// Returns the Nerd Font if available, otherwise falls back to Menlo,
    /// then to the system monospaced font.
    func terminalFont(size: CGFloat) -> NSFont {
        registerBundledFonts()
        return NSFont(name: Self.nerdFontName, size: size)
            ?? NSFont(name: "Menlo", size: size)
            ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// Returns the bold Nerd Font variant if available, otherwise falls back.
    func terminalBoldFont(size: CGFloat) -> NSFont {
        registerBundledFonts()
        return NSFont(name: Self.nerdFontBoldName, size: size)
            ?? NSFont(name: "Menlo-Bold", size: size)
            ?? NSFont.monospacedSystemFont(ofSize: size, weight: .bold)
    }
}
