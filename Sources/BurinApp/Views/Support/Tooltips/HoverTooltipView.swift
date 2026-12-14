//
//  HoverTooltipView.swift
//  burin
//
//  Rich hover tooltip for LSP hover results. Renders markdown content with
//  type signatures in monospace, documentation in regular text, and code
//  blocks with syntax highlighting. Parses TSDoc/JSDoc directives (@param,
//  @returns, @example, @link, @deprecated, @see, @throws). Supports
//  light/dark mode.
//

import SwiftUI
import AppKit
import BurinCore

// MARK: - Hover Tooltip Content Model

struct HoverTooltipContent {
    let symbolName: String
    let sections: [HoverSection]
    let sourceLanguage: String?
    var isDeprecated: Bool

    init(symbolName: String, sections: [HoverSection], sourceLanguage: String? = nil, isDeprecated: Bool = false) {
        self.symbolName = symbolName
        self.sections = sections
        self.sourceLanguage = sourceLanguage
        self.isDeprecated = isDeprecated
    }

    enum HoverSection {
        case codeSignature(String)
        case documentation(String)
        case codeBlock(language: String, code: String)
        case separator
        case parameterList([ParameterDoc])
        case returnType(type: String?, description: String)
        case example(code: String)
        case deprecation(String)
        case seeAlso([String])
        case throwsDoc(String)
    }

    struct ParameterDoc {
        let name: String
        let type: String?
        let description: String
    }
}

/// Tooltip chrome resolved from the selected theme pack. These are computed
/// so a live theme or scheme change is picked up the next time the tooltip
/// panel renders.
enum HoverTooltipPalette {
    static var background: NSColor {
        BurinColors.AppKit.background.withAlphaComponent(0.97)
    }

    static var border: NSColor {
        BurinColors.AppKit.panelBoundary
    }

    static let shadow = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return NSColor.black.withAlphaComponent(0.35)
        }
        return NSColor.black.withAlphaComponent(0.12)
    }

    static var primaryText: NSColor {
        BurinColors.AppKit.text
    }

    static var secondaryText: NSColor {
        BurinColors.AppKit.textMuted
    }

    static var accent: NSColor {
        BurinColors.AppKit.accent
    }
}
