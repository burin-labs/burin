// Native visual styles for the canonical ACP kinds. Tool facts and words
// are generated from the shared annotation registry.

import Foundation

// MARK: - Public types

/// Visual presentation metadata for a tool call. Each surface picks the
/// fields it needs and maps them to its native rendering API.
public struct ToolVisualStyle: Sendable, Equatable {
    /// Short human label, e.g. `"Read"`, `"Edit"`, `"Search"`. Sentence-cased
    /// (one word) so it can be used both as a transcript header and a chip
    /// label.
    public let label: String

    /// SF Symbol name for Apple platforms (BurinApp). Cross-platform
    /// surfaces can ignore this. Empty string is never returned.
    public let symbolName: String

    /// Unicode glyph fallback for surfaces that cannot render SF Symbols
    /// (TUI, CLI). Single grapheme cluster, may include emoji presentation
    /// variation selectors.
    public let glyph: String

    /// 6-digit hex color (without leading `#`) suitable for both ANSI 24-bit
    /// terminal rendering and SwiftUI `Color(hex:)` helpers. Each surface
    /// chooses whether to honor this directly or map via `semanticColor` to
    /// its own theme palette — the hex value is the visual-parity reference.
    public let colorHex: String

    /// Coarse semantic color bucket. Surfaces that have a typed theme
    /// palette (TUI `useThemePalette`, IDE `BurinColors`) prefer this so
    /// dark/light mode and accessibility overrides work correctly.
    public let semanticColor: SemanticColor

    /// Default verbosity for transcript display. `compact` collapses into
    /// rolled-up rows; `expanded` always shows on its own line.
    public let verbosity: Verbosity

    public init(
        label: String,
        symbolName: String,
        glyph: String,
        colorHex: String,
        semanticColor: SemanticColor,
        verbosity: Verbosity
    ) {
        self.label = label
        self.symbolName = symbolName
        self.glyph = glyph
        self.colorHex = colorHex
        self.semanticColor = semanticColor
        self.verbosity = verbosity
    }
}

/// Coarse semantic color buckets used by the IDE / TUI theme machinery.
/// Hex values in `ToolPresentation.colorHex` are the *fallback* — surfaces
/// with their own theme palettes should map this enum instead.
public enum SemanticColor: String, Sendable, CaseIterable, Codable {
    /// Read-only inspection: `read`, `search`, `fetch`, `think`.
    case read
    /// Mutating edit: `edit`.
    case edit
    /// Destructive mutation: `delete`, `move`.
    case destructive
    /// Shell/command execution: `execute`.
    case execute
    /// Catch-all for tools that don't slot into the buckets above.
    case neutral
}

/// Default rendering verbosity hint. Each surface still applies its own
/// rollup logic, but this lets us flag tools that should *always* be
/// rendered on their own line (e.g. user-visible side effects) versus
/// tools that are safe to collapse into a `(×N)` count.
public enum Verbosity: String, Sendable, CaseIterable, Codable {
    /// Safe to collapse into rolled-up rows by default.
    case compact
    /// Always show on its own row even in collapsed mode.
    case expanded
}

// MARK: - Registry

public enum ToolPresentationRegistry {
    /// Replace raw tool names in primary UI while preserving a descriptive
    /// title supplied by the runtime. A tool `ToolPresentation` knows reads as
    /// its plain label ("Read", "Made a plan"); an unknown tool keeps its title.
    public static func displayTitle(for name: String, title: String?, fallback: String) -> String {
        guard title == nil || title == name else { return title ?? fallback }
        let info = ToolPresentation.info(for: name)
        // `info(for:)` echoes an unknown name back as its own label.
        guard info.displayLabel != ToolPresentation.canonicalName(name) else { return title ?? fallback }
        return info.displayLabel
    }

    /// Look up presentation metadata by ACP `ToolKind`. Always returns a
    /// non-empty entry — `other` is the catch-all.
    public static func presentation(for kind: ACPToolKind) -> ToolVisualStyle {
        kindEntries[kind] ?? otherFallback
    }

    /// Look up presentation metadata by tool name. Resolves the name to a
    /// `ToolKind` via `kind(forName:)`, then returns the entry for that
    /// kind. The optional `kind` argument lets callers that already know
    /// the canonical kind (e.g. the future B2 ACP router) skip the
    /// name-to-kind classifier.
    public static func presentation(for name: String, kind: ACPToolKind? = nil) -> ToolVisualStyle {
        if let kind {
            return presentation(for: kind)
        }
        return presentation(for: self.kind(forName: name))
    }

    /// Map a tool name to its canonical ACP `ToolKind`. Falls back to
    /// `.other` for unrecognized names. Pipeline + host tools are folded
    /// into the same nine buckets that Harn's `ToolAnnotations` registry
    /// uses on the wire. Raw names win over the legacy alias table so
    /// destructive tools (e.g. `delete_file`, which the legacy table
    /// folds into `"edit"` for action-label purposes) still classify as
    /// `.delete` for visual rendering.
    public static func kind(forName name: String) -> ACPToolKind {
        let canonical = ToolPresentation.canonicalName(name)
        return (ToolCatalog.entries[name] ?? ToolCatalog.entries[canonical])?.kind ?? .other
    }

    /// Every ACP `ToolKind` returned by the registry. Useful for snapshot
    /// tests and the JSON resource generator.
    public static var allKinds: [ACPToolKind] { ACPToolKind.allCases }

    // MARK: - Static data

    /// Canonical entry per `ACPToolKind`. Keep these in sync with the
    /// `tool-presentation.json` resource consumed by the TUI.
    private static let kindEntries: [ACPToolKind: ToolVisualStyle] = [
        .read: ToolVisualStyle(
            label: "Read",
            symbolName: "doc.text.magnifyingglass",
            glyph: "📖",
            colorHex: "4A90E2",
            semanticColor: .read,
            verbosity: .compact
        ),
        .edit: ToolVisualStyle(
            label: "Edit",
            symbolName: "pencil",
            glyph: "✏️",
            colorHex: "F5A623",
            semanticColor: .edit,
            verbosity: .expanded
        ),
        .delete: ToolVisualStyle(
            label: "Delete",
            symbolName: "trash",
            glyph: "🗑",
            colorHex: "D0021B",
            semanticColor: .destructive,
            verbosity: .expanded
        ),
        .move: ToolVisualStyle(
            label: "Move",
            symbolName: "arrow.right.arrow.left",
            glyph: "↔",
            colorHex: "BD10E0",
            semanticColor: .destructive,
            verbosity: .expanded
        ),
        .search: ToolVisualStyle(
            label: "Search",
            symbolName: "magnifyingglass",
            glyph: "🔍",
            colorHex: "50E3C2",
            semanticColor: .read,
            verbosity: .compact
        ),
        .execute: ToolVisualStyle(
            label: "Run",
            symbolName: "terminal",
            glyph: "▶",
            colorHex: "7ED321",
            semanticColor: .execute,
            verbosity: .expanded
        ),
        .think: ToolVisualStyle(
            label: "Think",
            symbolName: "brain",
            glyph: "💭",
            colorHex: "9013FE",
            semanticColor: .read,
            verbosity: .compact
        ),
        .fetch: ToolVisualStyle(
            label: "Fetch",
            symbolName: "globe",
            glyph: "🌐",
            colorHex: "4A90E2",
            semanticColor: .read,
            verbosity: .compact
        ),
        .other: otherFallback
    ]

    private static let otherFallback = ToolVisualStyle(
        label: "Tool",
        symbolName: "wrench",
        glyph: "🔧",
        colorHex: "9B9B9B",
        semanticColor: .neutral,
        verbosity: .compact
    )

}
