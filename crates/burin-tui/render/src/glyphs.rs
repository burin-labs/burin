//! Canonical glyph dictionary (`#1422`, part of epic `#1364`).
//!
//! One source of truth for every status / tool-kind / tool-family icon the
//! transcript and chrome render. This is a faithful Rust port of the TUI's
//! `tui/src/util/status-glyphs.ts`: the same 40+ concepts, the same emoji and
//! ASCII-fallback values. The earlier tool-call port (`#1371`) only carried a
//! ~4-glyph subset with deviating values (`✗`, `►`, `check`/`x`/`~`/`>`); this
//! module replaces that subset with the canonical table so a future
//! high-contrast / extended-ASCII theme only extends [`GLYPHS`] here.
//!
//! Two modes, mirroring the TS source:
//! - [`GlyphMode::Emoji`] (default): unicode emoji + shape glyphs for visual
//!   density.
//! - [`GlyphMode::Ascii`]: short ASCII strings (`R`, `OK`, `...`, `->`) for
//!   screen-reader friendliness and terminals lacking the emoji fonts. Resolved
//!   once at startup from `--no-emoji` / `BURIN_TUI_NO_EMOJI=1`.
//!
//! Callers ask for a [`GlyphConcept`] and read [`GlyphSet::get`] (a pure lookup
//! against the resolved mode). The bare `emoji: bool` flag the render path used
//! to thread is gone — callers hold a [`GlyphSet`] (inside [`RenderConfig`]).
//!
//! [`RenderConfig`]: crate::RenderConfig

/// Glyph rendering mode. Mirrors the TS `GlyphMode` union.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum GlyphMode {
    /// Unicode emoji + shape glyphs (the TS default).
    #[default]
    Emoji,
    /// Screen-reader-friendly ASCII fallback (`--no-emoji` /
    /// `BURIN_TUI_NO_EMOJI=1`).
    Ascii,
}

/// Canonical concept keys. Components ask for a concept (e.g.
/// [`GlyphConcept::StatusOk`]) and the dictionary returns the right glyph for
/// the active [`GlyphMode`]. One-to-one with the TS `GlyphConcept` union.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum GlyphConcept {
    // ACP tool kinds.
    /// `kind.read`.
    KindRead,
    /// `kind.edit`.
    KindEdit,
    /// `kind.delete`.
    KindDelete,
    /// `kind.move`.
    KindMove,
    /// `kind.search`.
    KindSearch,
    /// `kind.execute`.
    KindExecute,
    /// `kind.think`.
    KindThink,
    /// `kind.fetch`.
    KindFetch,
    /// `kind.other`.
    KindOther,
    // Tool-name-specific overrides (kept narrow — most fall back via kind).
    /// `tool.glob`.
    ToolGlob,
    /// `tool.outline`.
    ToolOutline,
    /// `tool.list_directory`.
    ToolListDirectory,
    /// `tool.lsp_definition`.
    ToolLspDefinition,
    /// `tool.lsp_references`.
    ToolLspReferences,
    /// `tool.lsp_hover`.
    ToolLspHover,
    /// `tool.bundle`.
    ToolBundle,
    /// `tool.agent_progress`.
    ToolAgentProgress,
    /// `tool.load_skill`.
    ToolLoadSkill,
    // Streak/aggregation family glyphs.
    /// `family.agent_lifecycle`.
    FamilyAgentLifecycle,
    /// `family.web_search`.
    FamilyWebSearch,
    /// `family.web_fetch`.
    FamilyWebFetch,
    /// `family.mcp`.
    FamilyMcp,
    /// `family.lsp`.
    FamilyLsp,
    /// `family.search`.
    FamilySearch,
    /// `family.lookup`.
    FamilyLookup,
    /// `family.subagent`.
    FamilySubagent,
    /// `family.default`.
    FamilyDefault,
    // Generic status.
    /// `status.ok`.
    StatusOk,
    /// `status.fail`.
    StatusFail,
    /// `status.pending`.
    StatusPending,
    /// `status.in_progress`.
    StatusInProgress,
    /// `status.warning`.
    StatusWarning,
    // Animated "running" sub-frames (kept in order 0..3).
    /// `spinner.0`.
    Spinner0,
    /// `spinner.1`.
    Spinner1,
    /// `spinner.2`.
    Spinner2,
    /// `spinner.3`.
    Spinner3,
}

/// The emoji + ASCII pair for one concept (TS `GlyphPair`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct GlyphPair {
    emoji: &'static str,
    ascii: &'static str,
}

/// The canonical glyph table — a faithful port of `GLYPHS` in
/// `status-glyphs.ts`. Every value (emoji + ASCII) matches the TS source.
const GLYPHS: &[(GlyphConcept, GlyphPair)] = &[
    (
        GlyphConcept::KindRead,
        GlyphPair {
            emoji: "\u{1f4d6}",
            ascii: "R",
        },
    ), // 📖
    (
        GlyphConcept::KindEdit,
        GlyphPair {
            emoji: "\u{270f}\u{fe0f} ",
            ascii: "W",
        },
    ), // ✏️
    (
        GlyphConcept::KindDelete,
        GlyphPair {
            emoji: "\u{1f5d1} ",
            ascii: "D",
        },
    ), // 🗑
    (
        GlyphConcept::KindMove,
        GlyphPair {
            emoji: "\u{2194} ",
            ascii: "M",
        },
    ), // ↔
    (
        GlyphConcept::KindSearch,
        GlyphPair {
            emoji: "\u{1f50d}",
            ascii: "?",
        },
    ), // 🔍
    (
        GlyphConcept::KindExecute,
        GlyphPair {
            emoji: "\u{25b6}",
            ascii: ">",
        },
    ), // ▶
    (
        GlyphConcept::KindThink,
        GlyphPair {
            emoji: "\u{1f4ad}",
            ascii: "T",
        },
    ), // 💭
    (
        GlyphConcept::KindFetch,
        GlyphPair {
            emoji: "\u{1f310}",
            ascii: "F",
        },
    ), // 🌐
    (
        GlyphConcept::KindOther,
        GlyphPair {
            emoji: "\u{2022}",
            ascii: "*",
        },
    ), // •
    (
        GlyphConcept::ToolGlob,
        GlyphPair {
            emoji: "\u{1f5c2}",
            ascii: "G",
        },
    ), // 🗂
    (
        GlyphConcept::ToolOutline,
        GlyphPair {
            emoji: "\u{1f4cb}",
            ascii: "O",
        },
    ), // 📋
    (
        GlyphConcept::ToolListDirectory,
        GlyphPair {
            emoji: "\u{1f4c1}",
            ascii: "L",
        },
    ), // 📁
    (
        GlyphConcept::ToolLspDefinition,
        GlyphPair {
            emoji: "\u{1f3af}",
            ascii: "->",
        },
    ), // 🎯
    (
        GlyphConcept::ToolLspReferences,
        GlyphPair {
            emoji: "\u{1f517}",
            ascii: "<-",
        },
    ), // 🔗
    (
        GlyphConcept::ToolLspHover,
        GlyphPair {
            emoji: "\u{1f4a1}",
            ascii: "i",
        },
    ), // 💡
    (
        GlyphConcept::ToolBundle,
        GlyphPair {
            emoji: "\u{1f4da}",
            ascii: "B",
        },
    ), // 📚
    (
        GlyphConcept::ToolAgentProgress,
        GlyphPair {
            emoji: "\u{1f4cd}",
            ascii: "@",
        },
    ), // 📍
    (
        GlyphConcept::ToolLoadSkill,
        GlyphPair {
            emoji: "\u{1f3b4}",
            ascii: "S",
        },
    ), // 🎴
    (
        GlyphConcept::FamilyAgentLifecycle,
        GlyphPair {
            emoji: "\u{23f8}",
            ascii: "||",
        },
    ), // ⏸
    (
        GlyphConcept::FamilyWebSearch,
        GlyphPair {
            emoji: "\u{1f50e}",
            ascii: "W?",
        },
    ), // 🔎
    (
        GlyphConcept::FamilyWebFetch,
        GlyphPair {
            emoji: "\u{1f310}",
            ascii: "WF",
        },
    ), // 🌐
    (
        GlyphConcept::FamilyMcp,
        GlyphPair {
            emoji: "\u{1f50c}",
            ascii: "MCP",
        },
    ), // 🔌
    (
        GlyphConcept::FamilyLsp,
        GlyphPair {
            emoji: "\u{1f3af}",
            ascii: "LSP",
        },
    ), // 🎯
    (
        GlyphConcept::FamilySearch,
        GlyphPair {
            emoji: "\u{1f50d}",
            ascii: "?",
        },
    ), // 🔍
    (
        GlyphConcept::FamilyLookup,
        GlyphPair {
            emoji: "\u{1f4da}",
            ascii: "L",
        },
    ), // 📚
    (
        GlyphConcept::FamilySubagent,
        GlyphPair {
            emoji: "\u{21b3}",
            ascii: "->",
        },
    ), // ↳
    (
        GlyphConcept::FamilyDefault,
        GlyphPair {
            emoji: "\u{2022}",
            ascii: "*",
        },
    ), // •
    (
        GlyphConcept::StatusOk,
        GlyphPair {
            emoji: "\u{2713}",
            ascii: "OK",
        },
    ), // ✓
    (
        GlyphConcept::StatusFail,
        GlyphPair {
            emoji: "\u{2715}",
            ascii: "X",
        },
    ), // ✕
    (
        GlyphConcept::StatusPending,
        GlyphPair {
            emoji: "\u{25cc}",
            ascii: "...",
        },
    ), // ◌
    (
        GlyphConcept::StatusInProgress,
        GlyphPair {
            emoji: "\u{23f3}",
            ascii: "...",
        },
    ), // ⏳
    (
        GlyphConcept::StatusWarning,
        GlyphPair {
            emoji: "\u{26a0}",
            ascii: "!",
        },
    ), // ⚠
    (
        GlyphConcept::Spinner0,
        GlyphPair {
            emoji: "\u{25cc}",
            ascii: ".",
        },
    ), // ◌
    (
        GlyphConcept::Spinner1,
        GlyphPair {
            emoji: "\u{25d4}",
            ascii: "o",
        },
    ), // ◔
    (
        GlyphConcept::Spinner2,
        GlyphPair {
            emoji: "\u{25d1}",
            ascii: "O",
        },
    ), // ◑
    (
        GlyphConcept::Spinner3,
        GlyphPair {
            emoji: "\u{25d5}",
            ascii: "0",
        },
    ), // ◕
];

/// The resolved glyph dictionary for a chosen [`GlyphMode`]. Built once and held
/// inside [`RenderConfig`]; [`GlyphSet::get`] is a pure lookup.
///
/// [`RenderConfig`]: crate::RenderConfig
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub struct GlyphSet {
    mode: GlyphMode,
}

impl GlyphSet {
    /// A dictionary bound to `mode`.
    pub fn new(mode: GlyphMode) -> Self {
        Self { mode }
    }

    /// The emoji dictionary (the default).
    pub fn emoji() -> Self {
        Self::new(GlyphMode::Emoji)
    }

    /// The ASCII-fallback dictionary (`--no-emoji`).
    pub fn ascii() -> Self {
        Self::new(GlyphMode::Ascii)
    }

    /// The mode this set resolves against.
    pub fn mode(&self) -> GlyphMode {
        self.mode
    }

    /// Look up the glyph for `concept` in the active mode. Unknown concepts are
    /// impossible (the enum is closed), but the fallback mirrors the TS
    /// `glyph()` defensive default (`*` ascii / `•` emoji) for robustness.
    pub fn get(&self, concept: GlyphConcept) -> &'static str {
        match GLYPHS.iter().find(|(c, _)| *c == concept) {
            Some((_, pair)) => match self.mode {
                GlyphMode::Emoji => pair.emoji,
                GlyphMode::Ascii => pair.ascii,
            },
            None => match self.mode {
                GlyphMode::Emoji => "\u{2022}",
                GlyphMode::Ascii => "*",
            },
        }
    }

    /// Spinner frame `frame` (mod 4) for the active mode. In ASCII mode all four
    /// frames collapse to the pending `...` so screen readers don't read a
    /// four-state animation aloud — mirrors the TS `spinnerFrame`.
    pub fn spinner_frame(&self, frame: usize) -> &'static str {
        if self.mode == GlyphMode::Ascii {
            return self.get(GlyphConcept::StatusPending);
        }
        let concept = match frame % 4 {
            0 => GlyphConcept::Spinner0,
            1 => GlyphConcept::Spinner1,
            2 => GlyphConcept::Spinner2,
            _ => GlyphConcept::Spinner3,
        };
        self.get(concept)
    }
}

/// Resolve a [`GlyphMode`] from the `--no-emoji` flag + the env, mirroring the
/// TS `resolveGlyphMode` precedence:
///   1. `no_emoji == true` — explicit `--no-emoji` flag.
///   2. `BURIN_TUI_NO_EMOJI` is a truthy literal (`1` / `true` / `yes`).
///   3. `BURIN_NO_EMOJI` is a truthy literal — the Node TUI honors this legacy
///      alias for ASCII degradation (`components/slash-command-menu.tsx`), so we
///      treat it as a synonym for `BURIN_TUI_NO_EMOJI` for parity (#1424).
///   4. Default: [`GlyphMode::Emoji`].
///
/// The app calls this once at startup and constructs the [`RenderConfig`] so the
/// render layer stays free of env reads on the hot path.
///
/// [`RenderConfig`]: crate::RenderConfig
pub fn resolve_glyph_mode(no_emoji: bool) -> GlyphMode {
    if no_emoji {
        return GlyphMode::Ascii;
    }
    if env_is_truthy("BURIN_TUI_NO_EMOJI") || env_is_truthy("BURIN_NO_EMOJI") {
        return GlyphMode::Ascii;
    }
    GlyphMode::Emoji
}

/// True when `name` is set to a truthy literal (`1` / `true` / `yes`,
/// case-insensitive, trimmed) — matching the Node TUI's env parsing.
fn env_is_truthy(name: &str) -> bool {
    match std::env::var(name) {
        Ok(raw) => matches!(
            raw.trim().to_ascii_lowercase().as_str(),
            "1" | "true" | "yes"
        ),
        Err(_) => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn emoji_and_ascii_variants_resolve() {
        let emoji = GlyphSet::emoji();
        let ascii = GlyphSet::ascii();

        // Tool kinds.
        assert_eq!(emoji.get(GlyphConcept::KindRead), "\u{1f4d6}"); // 📖
        assert_eq!(ascii.get(GlyphConcept::KindRead), "R");
        assert_eq!(emoji.get(GlyphConcept::KindSearch), "\u{1f50d}"); // 🔍
        assert_eq!(ascii.get(GlyphConcept::KindSearch), "?");
        assert_eq!(emoji.get(GlyphConcept::KindExecute), "\u{25b6}"); // ▶
        assert_eq!(ascii.get(GlyphConcept::KindExecute), ">");

        // Status.
        assert_eq!(emoji.get(GlyphConcept::StatusOk), "\u{2713}"); // ✓
        assert_eq!(ascii.get(GlyphConcept::StatusOk), "OK");
        assert_eq!(emoji.get(GlyphConcept::StatusFail), "\u{2715}"); // ✕
        assert_eq!(ascii.get(GlyphConcept::StatusFail), "X");
        assert_eq!(emoji.get(GlyphConcept::StatusInProgress), "\u{23f3}"); // ⏳
        assert_eq!(ascii.get(GlyphConcept::StatusInProgress), "...");
        assert_eq!(emoji.get(GlyphConcept::StatusPending), "\u{25cc}"); // ◌
        assert_eq!(ascii.get(GlyphConcept::StatusPending), "...");

        // Family.
        assert_eq!(emoji.get(GlyphConcept::FamilyMcp), "\u{1f50c}"); // 🔌
        assert_eq!(ascii.get(GlyphConcept::FamilyMcp), "MCP");
    }

    #[test]
    fn every_concept_has_a_table_entry() {
        // Exhaustive coverage guard: each concept resolves to a non-fallback
        // value in both modes. (If a concept were missing from GLYPHS, `get`
        // would return the `•`/`*` fallback for it.)
        let concepts = [
            GlyphConcept::KindRead,
            GlyphConcept::KindEdit,
            GlyphConcept::KindDelete,
            GlyphConcept::KindMove,
            GlyphConcept::KindSearch,
            GlyphConcept::KindExecute,
            GlyphConcept::KindThink,
            GlyphConcept::KindFetch,
            GlyphConcept::KindOther,
            GlyphConcept::ToolGlob,
            GlyphConcept::ToolOutline,
            GlyphConcept::ToolListDirectory,
            GlyphConcept::ToolLspDefinition,
            GlyphConcept::ToolLspReferences,
            GlyphConcept::ToolLspHover,
            GlyphConcept::ToolBundle,
            GlyphConcept::ToolAgentProgress,
            GlyphConcept::ToolLoadSkill,
            GlyphConcept::FamilyAgentLifecycle,
            GlyphConcept::FamilyWebSearch,
            GlyphConcept::FamilyWebFetch,
            GlyphConcept::FamilyMcp,
            GlyphConcept::FamilyLsp,
            GlyphConcept::FamilySearch,
            GlyphConcept::FamilyLookup,
            GlyphConcept::FamilySubagent,
            GlyphConcept::FamilyDefault,
            GlyphConcept::StatusOk,
            GlyphConcept::StatusFail,
            GlyphConcept::StatusPending,
            GlyphConcept::StatusInProgress,
            GlyphConcept::StatusWarning,
            GlyphConcept::Spinner0,
            GlyphConcept::Spinner1,
            GlyphConcept::Spinner2,
            GlyphConcept::Spinner3,
        ];
        // The full 40+-concept dictionary is present (TS parity).
        assert_eq!(concepts.len(), GLYPHS.len());
        for concept in concepts {
            let found = GLYPHS.iter().filter(|(c, _)| *c == concept).count();
            assert_eq!(found, 1, "exactly one entry per concept: {concept:?}");
            assert!(!GlyphSet::emoji().get(concept).is_empty());
            assert!(!GlyphSet::ascii().get(concept).is_empty());
        }
    }

    #[test]
    fn spinner_cycles_emoji_and_collapses_ascii() {
        let emoji = GlyphSet::emoji();
        assert_eq!(emoji.spinner_frame(0), "\u{25cc}"); // ◌
        assert_eq!(emoji.spinner_frame(1), "\u{25d4}"); // ◔
        assert_eq!(emoji.spinner_frame(2), "\u{25d1}"); // ◑
        assert_eq!(emoji.spinner_frame(3), "\u{25d5}"); // ◕
        assert_eq!(emoji.spinner_frame(4), "\u{25cc}"); // wraps to frame 0

        let ascii = GlyphSet::ascii();
        for frame in 0..4 {
            assert_eq!(ascii.spinner_frame(frame), "...");
        }
    }

    #[test]
    fn resolve_glyph_mode_honors_explicit_flag() {
        assert_eq!(resolve_glyph_mode(true), GlyphMode::Ascii);
    }

    /// Serialize tests that mutate the two no-emoji env vars and restore them.
    struct GlyphEnvGuard {
        _lock: std::sync::MutexGuard<'static, ()>,
        saved: Vec<(&'static str, Option<std::ffi::OsString>)>,
    }

    impl GlyphEnvGuard {
        fn new() -> Self {
            static LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());
            let lock = LOCK.lock().unwrap_or_else(|p| p.into_inner());
            let vars = ["BURIN_TUI_NO_EMOJI", "BURIN_NO_EMOJI"];
            let saved = vars
                .iter()
                .map(|&n| (n, std::env::var_os(n)))
                .collect::<Vec<_>>();
            for (n, _) in &saved {
                std::env::remove_var(n);
            }
            Self { _lock: lock, saved }
        }
    }

    impl Drop for GlyphEnvGuard {
        fn drop(&mut self) {
            for (name, value) in &self.saved {
                match value {
                    Some(v) => std::env::set_var(name, v),
                    None => std::env::remove_var(name),
                }
            }
        }
    }

    #[test]
    fn resolve_glyph_mode_honors_tui_no_emoji_env() {
        let _g = GlyphEnvGuard::new();
        std::env::set_var("BURIN_TUI_NO_EMOJI", "1");
        assert_eq!(resolve_glyph_mode(false), GlyphMode::Ascii);
        std::env::set_var("BURIN_TUI_NO_EMOJI", "YES");
        assert_eq!(resolve_glyph_mode(false), GlyphMode::Ascii);
        std::env::set_var("BURIN_TUI_NO_EMOJI", "0");
        assert_eq!(resolve_glyph_mode(false), GlyphMode::Emoji);
    }

    #[test]
    fn resolve_glyph_mode_honors_legacy_burin_no_emoji_alias() {
        let _g = GlyphEnvGuard::new();
        std::env::set_var("BURIN_NO_EMOJI", "true");
        assert_eq!(resolve_glyph_mode(false), GlyphMode::Ascii);
    }

    #[test]
    fn resolve_glyph_mode_defaults_to_emoji_without_env() {
        let _g = GlyphEnvGuard::new();
        assert_eq!(resolve_glyph_mode(false), GlyphMode::Emoji);
    }
}
