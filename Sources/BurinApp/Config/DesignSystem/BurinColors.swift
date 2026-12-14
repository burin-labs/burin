//
//  BurinColors.swift
//  burin
//
//  Semantic color constants replacing repeated .opacity() patterns.
//  Use these instead of inline Color.X.opacity(Y) throughout views.
//

import Foundation
import BurinCore
import SwiftUI

enum BurinColors {
    enum BoundaryRole {
        case panel
        case separator

        var alpha: CGFloat {
            switch self {
            case .panel: 0.9
            case .separator: 0.45
            }
        }
    }

    private static var roles: BurinThemeRoles {
        semanticRoles(defaults: .standard)
    }

    /// Generated per-mode accents for the selected pack and resolved scheme.
    static var modeAccents: BurinThemeModeAccents {
        semanticModeAccents(defaults: .standard)
    }

    static func semanticRoles(defaults: UserDefaults) -> BurinThemeRoles {
        selectedColors(defaults: defaults).roles
    }

    /// Roles for the selected pack in an explicitly named scheme. Surfaces that
    /// pin their own light/dark appearance — the terminal, for one — resolve
    /// through this instead of the app-wide scheme preference.
    static func semanticRoles(
        scheme: BurinResolvedColorScheme,
        defaults: UserDefaults = .standard
    ) -> BurinThemeRoles {
        selectedPack(defaults: defaults).colors(for: scheme).roles
    }

    static func selectedPack(defaults: UserDefaults) -> BurinThemePack {
        defaults.string(forKey: ThemePreferenceKeys.pack)
            .flatMap(BurinThemePack.init(rawValue:)) ?? .defaultPack
    }

    static func semanticModeAccents(defaults: UserDefaults) -> BurinThemeModeAccents {
        selectedColors(defaults: defaults).modeAccents
    }

    static func selectedColors(defaults: UserDefaults) -> BurinThemeColors {
        let pack = selectedPack(defaults: defaults)
        let preference = defaults.string(forKey: ThemePreferenceKeys.colorScheme)
            .flatMap(BurinColorScheme.init(rawValue:)) ?? .defaultScheme
        let scheme: BurinResolvedColorScheme = switch preference {
        case .dark:
            .dark
        case .light:
            .light
        case .system:
            defaults.string(forKey: "AppleInterfaceStyle")?.lowercased() == "dark" ? .dark : .light
        }
        return pack.colors(for: scheme)
    }

    // MARK: - Backgrounds

    /// Subtle background for hover states on primary-colored elements.
    static var hoverFill: Color { roles.text.swiftUIColor.opacity(0.08) }

    /// Near-invisible fill used as a base to animate from (avoids pop-in).
    static var hoverFillIdle: Color { roles.text.swiftUIColor.opacity(0.0001) }

    /// Light section background (code blocks, grouped content).
    static var sectionBackground: Color { roles.codeBackground.swiftUIColor }

    /// Root app background from the selected theme pack.
    static var appBackground: Color { roles.background.swiftUIColor }

    /// Faint neutral hover or badge fill used across list rows and chips.
    static var surfaceSubtle: Color { roles.surfaceMuted.swiftUIColor }

    /// Very subtle surface tint for cards and chat bubbles.
    static var surfaceTint: Color { roles.surface.swiftUIColor }

    /// Slightly stronger surface for selected/active items.
    static var surfaceSelected: Color { roles.selectedBackground.swiftUIColor }

    /// Neutral chrome background used for low-contrast cards and tooltips.
    static var surfaceChrome: Color { roles.surface.swiftUIColor }

    /// Subtle stroke used around inputs and segmented chips.
    static var borderSubtle: Color { boundary(.separator) }

    // MARK: - Diff colors

    /// Added line background in diffs.
    static var diffAdded: Color { roles.success.swiftUIColor.opacity(0.15) }

    /// Removed line background in diffs.
    static var diffRemoved: Color { roles.danger.swiftUIColor.opacity(0.15) }

    /// Changed/modified highlight.
    static var diffChanged: Color { roles.info.swiftUIColor.opacity(0.10) }

    /// Solid green for additive labels (+N counts, "added" chips). The
    /// `diffAdded` background above is translucent and unreadable as text.
    static var diffAddedStrong: Color { roles.success.swiftUIColor }

    /// Solid red for subtractive labels (-N counts, "removed" chips).
    static var diffRemovedStrong: Color { roles.danger.swiftUIColor }

    /// Solid red fill for the destructive "reject" action in diff review.
    static var diffRejectFill: Color { roles.danger.swiftUIColor }

    /// Solid amber for modified/renamed entries in git status and diff summaries.
    static var diffModifiedStrong: Color { roles.warning.swiftUIColor }

    /// Modified line background in diffs.
    static var diffModified: Color { roles.warning.swiftUIColor.opacity(0.15) }

    // MARK: - Status colors

    /// Solid informational status (running, active, in progress, neutral notices).
    static var info: Color { roles.info.swiftUIColor }

    /// Faint informational background for chips and callouts.
    static var infoSubtle: Color { roles.info.swiftUIColor.opacity(0.10) }

    /// Solid success status.
    static var success: Color { roles.success.swiftUIColor }

    /// Solid danger status.
    static var danger: Color { roles.danger.swiftUIColor }

    /// Solid warning status.
    static var warning: Color { roles.warning.swiftUIColor }

    /// Subtle warning background for conflict banners and cautionary callouts.
    static var warningSubtle: Color { roles.warning.swiftUIColor.opacity(0.08) }

    /// Slightly stronger warning background for caution actions.
    static var warningMuted: Color { roles.warning.swiftUIColor.opacity(0.15) }

    // MARK: - Model reasoning

    /// Emphasis for model-authored work: thinking, assistant turns, LLM spans,
    /// delegated subagents, and skill activity. Distinct from `accent` in every
    /// pack so transcript and trace chrome stays legible beside tool activity.
    static var reasoning: Color { roles.reasoning.swiftUIColor }

    /// Faint reasoning background for thinking chips and delegation cards.
    static var reasoningSubtle: Color { roles.reasoning.swiftUIColor.opacity(0.08) }

    // MARK: - Accent

    /// Standard accent from the selected generated theme pack.
    static var accent: Color { roles.accent.swiftUIColor }

    /// Complementary cool accent used in brand gradients and secondary emphasis.
    static var accentSecondary: Color { roles.info.swiftUIColor }

    /// Subtle accent background (selected tabs, active indicators).
    static var accentSubtle: Color { accent.opacity(0.12) }

    /// Accent background used for selected pills and light callouts.
    static var accentMuted: Color { accent.opacity(0.1) }

    /// Very faint accent wash for backgrounds.
    static var accentWash: Color { accent.opacity(0.05) }

    /// Stronger accent emphasis for selected list rows and focused states.
    static var accentOverlay: Color { accent.opacity(0.18) }

    // MARK: - Borders & separators

    /// Major pane and settings-card boundary. The base color remains pack-owned.
    static var panelBoundary: Color { boundary(.panel) }

    /// Subtle internal separator, intentionally quieter than a pane boundary.
    static var border: Color { boundary(.separator) }

    static func boundary(
        _ role: BoundaryRole,
        increasedContrast: Bool = false,
        defaults: UserDefaults = .standard
    ) -> Color {
        Color(nsColor: boundaryNSColor(
            role, increasedContrast: increasedContrast, defaults: defaults
        ))
    }

    static func boundaryNSColor(
        _ role: BoundaryRole,
        increasedContrast: Bool = false,
        defaults: UserDefaults = .standard
    ) -> NSColor {
        boundaryNSColor(
            role, roles: semanticRoles(defaults: defaults), increasedContrast: increasedContrast
        )
    }

    static func boundaryNSColor(
        _ role: BoundaryRole,
        pack: BurinThemePack,
        scheme: BurinResolvedColorScheme,
        increasedContrast: Bool = false
    ) -> NSColor {
        boundaryNSColor(
            role, roles: pack.colors(for: scheme).roles, increasedContrast: increasedContrast
        )
    }

    private static func boundaryNSColor(
        _ role: BoundaryRole,
        roles: BurinThemeRoles,
        increasedContrast: Bool
    ) -> NSColor {
        let alpha: CGFloat
        if increasedContrast {
            alpha = role == .panel ? 1 : 0.7
        } else {
            alpha = role.alpha
        }
        return roles.border.nsColor.withAlphaComponent(alpha)
    }

    /// Slightly stronger border for focused elements.
    static var borderFocused: Color { roles.overlayBorder.swiftUIColor }

    // MARK: - Text

    /// Muted secondary text.
    static var textMuted: Color { roles.muted.swiftUIColor }

    /// Dimmed text for less important information.
    static var textDimmed: Color { roles.subtle.swiftUIColor }

    // MARK: - AppKit chrome

    /// AppKit projections of the same roles, for the NSView-backed editor,
    /// gutter, and terminal chrome that cannot take a SwiftUI `Color`.
    enum AppKit {
        /// Editor background for NSView-backed terminals and canvases.
        static var background: NSColor { roles.background.nsColor }

        /// Primary text for NSView-backed terminals.
        static var text: NSColor { roles.text.nsColor }

        /// Background for a surface that pins its own light/dark appearance.
        static func background(_ scheme: BurinResolvedColorScheme) -> NSColor {
            semanticRoles(scheme: scheme).background.nsColor
        }

        /// Primary text for a surface that pins its own light/dark appearance.
        static func text(_ scheme: BurinResolvedColorScheme) -> NSColor {
            semanticRoles(scheme: scheme).text.nsColor
        }

        /// Accent for NSView-backed overlays and tooltips.
        static var accent: NSColor { roles.accent.nsColor }

        /// Hairline border for NSView-backed overlays and tooltips.
        static var border: NSColor { boundaryNSColor(.separator) }

        /// Major pane boundary for NSView-backed surfaces.
        static var panelBoundary: NSColor { boundaryNSColor(.panel) }

        /// Secondary text for NSView-backed overlays and tooltips.
        static var textMuted: NSColor { roles.muted.nsColor }

        /// Added-line wash in the inline editor and merge gutter.
        static var diffAdded: NSColor { roles.success.nsColor.withAlphaComponent(0.15) }

        /// Removed-line wash in the inline editor and merge gutter.
        static var diffRemoved: NSColor { roles.danger.nsColor.withAlphaComponent(0.12) }

        /// Solid added marker for gutter glyphs.
        static var diffAddedStrong: NSColor { roles.success.nsColor }

        /// Solid removed marker for gutter glyphs.
        static var diffRemovedStrong: NSColor { roles.danger.nsColor }

        /// Conflict marker line color in the merge editor.
        static var conflictMarker: NSColor { roles.warning.nsColor }

        /// Conflict marker line background in the merge editor.
        static var conflictMarkerBackground: NSColor {
            roles.warning.nsColor.withAlphaComponent(0.12)
        }
    }
}
