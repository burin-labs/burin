//! Shared render palette (`#1422`, part of epic `#1364`).
//!
//! One source of truth for every color the render path paints, replacing the
//! `Color::Magenta` / `Color::Cyan` / per-status literals that were scattered
//! across `render/`. Palette values are generated from the cross-surface
//! `spec/theme-packs.json` authority, giving the IDE and TUI one contract to
//! consume instead of independent color tables.
//!
//! The [`Palette`] exposes the same named roles as the TS `ThemePalette`
//! (`text`, `muted`, `accent`, `info`, `warning`, `success`, `danger`, `code`,
//! …) as ratatui [`Color`]s. The [`Theme::Dark`] / [`Theme::Light`] split is the
//! resolved color scheme; [`ThemePack`] selects Cornflower Garden or Heritage
//! Violet before the active agent mode overlays its semantic accent.
//!
//! [`Palette`] is held inside [`RenderConfig`]; the render layer reads named
//! roles off it instead of hard-coding literals.
//!
//! [`RenderConfig`]: crate::RenderConfig

use ratatui::style::Color;

use burin_tui_state::AgentMode;
pub use burin_tui_util::theme_packs_generated::ThemePack;
use burin_tui_util::theme_packs_generated::{ResolvedColorScheme, ThemeColor, ThemeModeAccents};

use crate::termcaps::{downsample, ColorProfile};

/// Resolved light/dark theme. Mirrors the TS `ResolvedTheme` union.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum Theme {
    /// The dark theme (the TS default when detection is inconclusive).
    #[default]
    Dark,
    /// The light theme.
    Light,
}

impl Theme {
    const fn resolved(self) -> ResolvedColorScheme {
        match self {
            Self::Dark => ResolvedColorScheme::Dark,
            Self::Light => ResolvedColorScheme::Light,
        }
    }
}

const fn color(value: ThemeColor) -> Color {
    Color::Rgb(value.red, value.green, value.blue)
}

/// The full set of named color roles for a resolved theme. Field-for-field a
/// port of the TS `ThemePalette` color roles (minus `name`/`colorProfile`,
/// which are bookkeeping). Built by [`Palette::for_mode`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Palette {
    /// Which named theme pack this palette resolves.
    pub pack: ThemePack,
    /// Which theme this palette resolves.
    pub theme: Theme,
    /// App background.
    pub background: Color,
    /// Panel/surface background.
    pub surface: Color,
    /// Muted surface background.
    pub surface_muted: Color,
    /// Selected-row background.
    pub selected_background: Color,
    /// Selected-row text.
    pub selected_text: Color,
    /// Primary body text.
    pub text: Color,
    /// Muted text (secondary chrome).
    pub muted: Color,
    /// Subtle text (tertiary chrome — the dim-row color).
    pub subtle: Color,
    /// Placeholder/input-hint text.
    pub placeholder: Color,
    /// Border color.
    pub border: Color,
    /// Mode accent (drives the `Burin` lane + header chip).
    pub accent: Color,
    /// Foreground painted on accent and semantic-color fills.
    pub on_emphasis: Color,
    /// Informational color (links, headings).
    pub info: Color,
    /// Warning color (running, approaching-cap).
    pub warning: Color,
    /// Success color (ok, additions).
    pub success: Color,
    /// Danger color (errors, removals, denials).
    pub danger: Color,
    /// Model-authored work: thinking, assistant turns, delegated subagents.
    pub reasoning: Color,
    /// Inline-code + code-block foreground.
    pub code: Color,
    /// Code-block background.
    pub code_background: Color,
    /// Overlay border.
    pub overlay_border: Color,
    /// Overlay text.
    pub overlay_text: Color,
    /// Overlay scrim base color; callers choose opacity where supported.
    pub scrim: Color,
    /// Elevation shadow base color; callers choose opacity where supported.
    pub shadow: Color,
}

impl Default for Palette {
    fn default() -> Self {
        Self::for_mode(Theme::Dark, AgentMode::Agent)
    }
}

impl Palette {
    /// Build the default Cornflower Garden palette for `theme` + `mode`.
    pub fn for_mode(theme: Theme, mode: AgentMode) -> Self {
        Self::for_pack(ThemePack::default(), theme, mode)
    }

    /// Resolve one generated theme pack and overlay the active mode accent.
    pub fn for_pack(pack: ThemePack, theme: Theme, mode: AgentMode) -> Self {
        let generated = pack.colors(theme.resolved());
        let roles = generated.roles;
        Self {
            pack,
            theme,
            background: color(roles.background),
            surface: color(roles.surface),
            surface_muted: color(roles.surface_muted),
            selected_background: color(roles.selected_background),
            selected_text: color(roles.selected_text),
            text: color(roles.text),
            muted: color(roles.muted),
            subtle: color(roles.subtle),
            placeholder: color(roles.placeholder),
            border: color(roles.border),
            accent: color(mode_color(generated.mode_accents, mode)),
            on_emphasis: color(roles.on_emphasis),
            info: color(roles.info),
            warning: color(roles.warning),
            success: color(roles.success),
            danger: color(roles.danger),
            reasoning: color(roles.reasoning),
            code: color(roles.code),
            code_background: color(roles.code_background),
            overlay_border: color(roles.overlay_border),
            overlay_text: color(roles.overlay_text),
            scrim: color(roles.scrim),
            shadow: color(roles.shadow),
        }
    }

    /// Project every color role onto one negotiated terminal color profile.
    /// This is the sole palette-level degradation point: renderers keep using
    /// semantic roles and never need to inspect terminal capability details.
    pub fn for_color_profile(self, profile: ColorProfile) -> Self {
        Self {
            pack: self.pack,
            theme: self.theme,
            background: downsample(self.background, profile),
            surface: downsample(self.surface, profile),
            surface_muted: downsample(self.surface_muted, profile),
            selected_background: downsample(self.selected_background, profile),
            selected_text: downsample(self.selected_text, profile),
            text: downsample(self.text, profile),
            muted: downsample(self.muted, profile),
            subtle: downsample(self.subtle, profile),
            placeholder: downsample(self.placeholder, profile),
            border: downsample(self.border, profile),
            accent: downsample(self.accent, profile),
            on_emphasis: downsample(self.on_emphasis, profile),
            info: downsample(self.info, profile),
            warning: downsample(self.warning, profile),
            success: downsample(self.success, profile),
            danger: downsample(self.danger, profile),
            reasoning: downsample(self.reasoning, profile),
            code: downsample(self.code, profile),
            code_background: downsample(self.code_background, profile),
            overlay_border: downsample(self.overlay_border, profile),
            overlay_text: downsample(self.overlay_text, profile),
            scrim: downsample(self.scrim, profile),
            shadow: downsample(self.shadow, profile),
        }
    }
}

const fn mode_color(accents: ThemeModeAccents, mode: AgentMode) -> ThemeColor {
    match mode {
        AgentMode::Agent => accents.agent,
        AgentMode::Plan => accents.plan,
        AgentMode::Ask => accents.ask,
        AgentMode::Architect => accents.architect,
    }
}

/// Per-mode accent for the default Cornflower Garden pack.
pub fn mode_accent(mode: AgentMode, theme: Theme) -> Color {
    mode_accent_for_pack(ThemePack::default(), mode, theme)
}

/// Per-mode accent for an explicit generated theme pack.
pub fn mode_accent_for_pack(pack: ThemePack, mode: AgentMode, theme: Theme) -> Color {
    color(mode_color(pack.colors(theme.resolved()).mode_accents, mode))
}

/// Resolve a [`Theme`] from a theme-mode string (`auto` | `dark` | `light`),
/// mirroring the TS `resolveThemeName`, reading the live process environment
/// for the `auto` probe. See [`resolve_theme_in_env`] for the pure form and for
/// exactly what `auto` will and will not conclude.
pub fn resolve_theme(theme_mode: &str) -> Theme {
    resolve_theme_in_env(theme_mode, &crate::termcaps::process_env())
}

/// Resolve a [`Theme`] from a theme-mode string against an explicit environment
/// snapshot. Deterministic and testable; [`resolve_theme`] is the live wrapper.
///
/// `dark` and `light` are the user's explicit answer and never consult the
/// environment. `auto` — the default — asks `COLORFGBG`, and **only**
/// `COLORFGBG`:
///
/// - The variable is `fg;bg` or `fg;<ornament>;bg`; the background is the last
///   field. Terminals that set it (urxvt, konsole, and the shells/multiplexers
///   that forward it) use ANSI indices, and the long-standing convention — the
///   same one Vim's `'background'` detection uses — reads `0..=6` and `8` as a
///   dark background and `7` and `9..=15` as a light one.
/// - Anything else resolves [`Theme::Dark`]: unset, empty, non-numeric
///   (`default`), out of range, or a trailing field that is not an index. Most
///   terminals never set `COLORFGBG` at all, so this fallback is the common
///   path and is bit-identical to the behavior before detection existed.
///
/// The asymmetry is deliberate. `auto` only ever *upgrades* to [`Theme::Light`]
/// on a positive, unambiguous statement from the terminal, because the palette
/// background is never painted — the TUI draws onto whatever the terminal
/// already shows — so guessing `Light` on a dark terminal would paint dark text
/// onto a dark background and be worse than the status quo.
///
/// **Blind spot:** the OSC 11 (`ESC ] 11 ; ? ST`) background query is the
/// detection that most modern terminals actually answer, and it is not
/// implemented — it needs a raw-mode read with a timeout on the TTY, not an
/// environment lookup. Terminals that answer OSC 11 but do not export
/// `COLORFGBG` (Terminal.app, iTerm2, VS Code's terminal) still land on
/// [`Theme::Dark`] under `auto`, so a light-terminal user there still sets
/// `theme: light` by hand.
pub fn resolve_theme_in_env(theme_mode: &str, env: &crate::termcaps::Env) -> Theme {
    match theme_mode {
        "light" => Theme::Light,
        "dark" => Theme::Dark,
        "auto" => {
            theme_from_colorfgbg(env.get("COLORFGBG").map(String::as_str)).unwrap_or(Theme::Dark)
        }
        // An unrecognized value is a config typo, not a request to detect.
        _ => Theme::Dark,
    }
}

/// The terminal background announced by a `COLORFGBG` value, or `None` when the
/// value is absent, malformed, or does not name an ANSI index. `None` is the
/// "did not look / could not tell" answer and must not be read as `Dark`.
fn theme_from_colorfgbg(value: Option<&str>) -> Option<Theme> {
    let fields: Vec<&str> = value?.split(';').collect();
    // A bare value with no `;` is not the documented `fg;bg` shape. Refuse it
    // rather than reading a lone number as a background.
    if fields.len() < 2 {
        return None;
    }
    let background = fields.last()?.trim();
    match background.parse::<u8>().ok()? {
        0..=6 | 8 => Some(Theme::Dark),
        7 | 9..=15 => Some(Theme::Light),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::termcaps::Env;
    use std::path::{Path, PathBuf};

    #[test]
    fn dark_palette_exposes_expected_named_roles() {
        let p = Palette::for_mode(Theme::Dark, AgentMode::Agent);
        assert_eq!(p.pack, ThemePack::CornflowerGarden);
        assert_eq!(p.theme, Theme::Dark);
        // Named roles come from the generated Cornflower Garden authority.
        assert_eq!(p.text, Color::Rgb(0xf3, 0xf4, 0xf6));
        assert_eq!(p.info, Color::Rgb(0x4f, 0xc3, 0xc8));
        assert_eq!(p.warning, Color::Rgb(0xfa, 0xcc, 0x15));
        assert_eq!(p.success, Color::Rgb(0x78, 0xbf, 0xa3));
        assert_eq!(p.danger, Color::Rgb(0xff, 0x7a, 0x70));
        assert_eq!(p.code, Color::Rgb(0x79, 0xd4, 0xd8));
        assert_eq!(p.subtle, Color::Rgb(0xaa, 0xb8, 0xca));
        assert_eq!(p.accent, Color::Rgb(0x64, 0x95, 0xed));
    }

    #[test]
    fn light_palette_uses_light_roles_and_accent() {
        let p = Palette::for_mode(Theme::Light, AgentMode::Plan);
        assert_eq!(p.theme, Theme::Light);
        assert_eq!(p.text, Color::Rgb(0x11, 0x18, 0x27));
        assert_eq!(p.danger, Color::Rgb(0xb4, 0x23, 0x18));
        assert_eq!(p.accent, Color::Rgb(0x28, 0x7f, 0x82));
    }

    #[test]
    fn mode_accent_uses_cornflower_default() {
        assert_eq!(
            mode_accent(AgentMode::Agent, Theme::Dark),
            Color::Rgb(0x64, 0x95, 0xed)
        );
        assert_eq!(
            mode_accent(AgentMode::Plan, Theme::Dark),
            Color::Rgb(0x4f, 0xc3, 0xc8)
        );
        assert_eq!(
            mode_accent(AgentMode::Ask, Theme::Dark),
            Color::Rgb(0x78, 0xbf, 0xa3)
        );
        assert_eq!(
            mode_accent(AgentMode::Architect, Theme::Dark),
            Color::Rgb(0xf4, 0xb8, 0x60)
        );
        assert_eq!(
            mode_accent(AgentMode::Agent, Theme::Light),
            Color::Rgb(0x31, 0x5f, 0xbd)
        );
        assert_eq!(
            mode_accent(AgentMode::Architect, Theme::Light),
            Color::Rgb(0x95, 0x52, 0x0a)
        );
    }

    #[test]
    fn reasoning_role_resolves_per_pack_and_stays_distinct_from_accent_and_info() {
        // Cornflower Garden dark, straight from the generated authority.
        let cornflower =
            Palette::for_pack(ThemePack::CornflowerGarden, Theme::Dark, AgentMode::Ask);
        assert_eq!(cornflower.reasoning, Color::Rgb(0xa9, 0x9b, 0xf0));

        let heritage = Palette::for_pack(ThemePack::HeritageViolet, Theme::Dark, AgentMode::Ask);
        assert_eq!(heritage.reasoning, Color::Rgb(0xe7, 0xa0, 0xdc));

        // Transcript and trace chrome place tool activity beside model work in
        // one view, so these three must never collapse onto each other.
        for pack in [ThemePack::CornflowerGarden, ThemePack::HeritageViolet] {
            for theme in [Theme::Dark, Theme::Light] {
                let palette = Palette::for_pack(pack, theme, AgentMode::Agent);
                assert_ne!(palette.reasoning, palette.accent, "{pack:?}/{theme:?}");
                assert_ne!(palette.reasoning, palette.info, "{pack:?}/{theme:?}");
                assert_ne!(palette.reasoning, palette.text, "{pack:?}/{theme:?}");
            }
        }
    }

    #[test]
    fn heritage_violet_remains_an_explicit_pack() {
        let palette = Palette::for_pack(ThemePack::HeritageViolet, Theme::Dark, AgentMode::Agent);
        assert_eq!(palette.pack, ThemePack::HeritageViolet);
        assert_eq!(palette.background, Color::Rgb(0x11, 0x10, 0x18));
        assert_eq!(palette.accent, Color::Rgb(0xb7, 0x94, 0xf6));
    }

    /// Every palette's muted role must clear the 4.5:1 WCAG AA floor against
    /// its own background. This is the palette-level half of the AA contract;
    /// `muted_text_the_render_path_paints_clears_wcag_aa` measures what the
    /// render functions actually emit.
    ///
    /// No theme-neutral constant can satisfy this: the balanced optimum against
    /// both `#0b1020` and `#f8fafc` is 4.25:1, which is why muted text is a
    /// per-theme role rather than a shared grey (bc#6322).
    #[test]
    fn palette_muted_role_clears_wcag_aa_on_every_pack_and_theme() {
        const AA: f64 = 4.5;
        for pack in [ThemePack::CornflowerGarden, ThemePack::HeritageViolet] {
            for theme in [Theme::Dark, Theme::Light] {
                let palette = Palette::for_pack(pack, theme, AgentMode::Agent);
                let ratio = burin_tui_widgets::contrast_ratio(palette.subtle, palette.background)
                    .expect("palette roles are 24-bit colors");
                assert!(
                    ratio >= AA,
                    "muted (`subtle`) text on {pack:?}/{theme:?} is {ratio:.2}:1, \
                     below the {AA}:1 WCAG AA floor"
                );
            }
        }
    }

    #[test]
    fn explicit_theme_modes_never_consult_the_environment() {
        let light_bg: Env = [("COLORFGBG".to_string(), "0;15".to_string())]
            .into_iter()
            .collect();
        let dark_bg: Env = [("COLORFGBG".to_string(), "15;0".to_string())]
            .into_iter()
            .collect();
        for env in [&light_bg, &dark_bg] {
            assert_eq!(resolve_theme_in_env("light", env), Theme::Light);
            assert_eq!(resolve_theme_in_env("dark", env), Theme::Dark);
        }
    }

    #[test]
    fn auto_reads_a_light_background_only_from_an_unambiguous_colorfgbg() {
        fn auto(colorfgbg: Option<&str>) -> Theme {
            let env: Env = colorfgbg
                .map(|value| ("COLORFGBG".to_string(), value.to_string()))
                .into_iter()
                .collect();
            resolve_theme_in_env("auto", &env)
        }

        // Terminals that announce a light background get the light palette.
        assert_eq!(auto(Some("0;15")), Theme::Light);
        assert_eq!(auto(Some("0;7")), Theme::Light);
        // The rxvt three-field form puts the background last.
        assert_eq!(auto(Some("0;default;15")), Theme::Light);

        // A dark background stays dark.
        assert_eq!(auto(Some("15;0")), Theme::Dark);
        assert_eq!(auto(Some("7;8")), Theme::Dark);

        // Every "could not tell" answer falls back to today's dark default
        // rather than guessing light onto a dark terminal.
        assert_eq!(auto(None), Theme::Dark);
        assert_eq!(auto(Some("")), Theme::Dark);
        assert_eq!(auto(Some("15;default")), Theme::Dark);
        assert_eq!(auto(Some("15")), Theme::Dark);
        assert_eq!(auto(Some("0;255")), Theme::Dark);
        assert_eq!(auto(Some("0;-1")), Theme::Dark);
    }

    #[test]
    fn unrecognized_theme_modes_stay_dark_without_detecting() {
        let light_bg: Env = [("COLORFGBG".to_string(), "0;15".to_string())]
            .into_iter()
            .collect();
        // A config typo is not a request to detect.
        assert_eq!(resolve_theme_in_env("nonsense", &light_bg), Theme::Dark);
        assert_eq!(resolve_theme_in_env("", &light_bg), Theme::Dark);
    }

    #[test]
    fn no_named_color_bypass() {
        let manifest_dir = Path::new(env!("CARGO_MANIFEST_DIR"));
        let tui_dir = manifest_dir
            .parent()
            .expect("burin-tui render crate has a parent directory");
        let mut rust_files = Vec::new();
        collect_rust_files(tui_dir, &mut rust_files);
        rust_files.sort();

        let mut violations = Vec::new();
        for path in rust_files {
            if is_named_color_authority(&path) {
                continue;
            }
            let source = std::fs::read_to_string(&path)
                .unwrap_or_else(|err| panic!("failed to read {}: {err}", path.display()));
            for (line_index, line) in source.lines().enumerate() {
                let trimmed = line.trim_start();
                if trimmed.starts_with("//") || trimmed.starts_with('*') {
                    continue;
                }
                for named in NAMED_COLOR_LITERALS {
                    let token = format!("Color::{named}");
                    if line.contains(&token) {
                        violations.push(format!(
                            "{}:{}: {token}",
                            path.strip_prefix(tui_dir).unwrap_or(&path).display(),
                            line_index + 1
                        ));
                    }
                }
            }
        }

        assert!(
            violations.is_empty(),
            "named ratatui color literals must flow through Palette or termcap conversion:\n{}",
            violations.join("\n")
        );
    }

    const NAMED_COLOR_LITERALS: &[&str] = &[
        "Black",
        "Red",
        "Green",
        "Yellow",
        "Blue",
        "Magenta",
        "Cyan",
        "Gray",
        "DarkGray",
        "LightRed",
        "LightGreen",
        "LightYellow",
        "LightBlue",
        "LightMagenta",
        "LightCyan",
        "White",
    ];

    fn collect_rust_files(dir: &Path, out: &mut Vec<PathBuf>) {
        for entry in std::fs::read_dir(dir)
            .unwrap_or_else(|err| panic!("failed to read {}: {err}", dir.display()))
        {
            let entry = entry.expect("directory entry is readable");
            let path = entry.path();
            if path.is_dir() {
                if path.file_name().and_then(|name| name.to_str()) != Some("target") {
                    collect_rust_files(&path, out);
                }
            } else if path.extension().and_then(|ext| ext.to_str()) == Some("rs")
                && path
                    .components()
                    .any(|component| component.as_os_str() == "src")
            {
                out.push(path);
            }
        }
    }

    fn is_named_color_authority(path: &Path) -> bool {
        path.ends_with("render/src/theme.rs") || path.ends_with("render/src/termcaps.rs")
    }
}
