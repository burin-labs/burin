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

    func registerBundledFonts() {
        guard !registered else { return }
        registered = true

        let fontNames = [
            "JetBrainsMonoNerdFontMono-Regular",
            "JetBrainsMonoNerdFontMono-Bold",
            "JetBrainsMonoNerdFontMono-Italic",
            "Manrope-Variable"
        ]

        for name in fontNames {
            // Try Bundle.main first (for .app bundles)
            if let url = Bundle.main.url(forResource: name, withExtension: "ttf") {
                var error: Unmanaged<CFError>?
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error)
                continue
            }

            // Try SPM-style resource path relative to source
            let spmPath = (
                (#filePath as NSString).deletingLastPathComponent as NSString
            ).appendingPathComponent("../Resources/Fonts/\(name).ttf")
            if FileManager.default.fileExists(atPath: spmPath) {
                let fileURL = URL(fileURLWithPath: spmPath)
                var error: Unmanaged<CFError>?
                CTFontManagerRegisterFontsForURL(fileURL as CFURL, .process, &error)
            }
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
