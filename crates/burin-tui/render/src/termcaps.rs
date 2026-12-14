//! Terminal-capability detection and fallbacks for the Rust/ratatui TUI.
//!
//! Ports the TS terminal stack under `tui/src/util/` so the Rust surface
//! negotiates the same capabilities from the same environment:
//!
//! - [`ColorProfile`] detection + [`downsample`] — live detection delegates to
//!   `supports-color`; the pure env helper keeps deterministic coverage for
//!   Burin overrides and renderer tests.
//! - Kitty keyboard protocol enable-gating + CSI-u decode —
//!   `tui/src/util/kitty-keyboard.ts`. The actual push/pop is done by crossterm
//!   in `app/src/main.rs`; this module owns the *gate* (`BURIN_KITTY_KEYBOARD`,
//!   `TERM=dumb`, TTY) and a pure decoder for tests / fallback parsing.
//! - Mouse-mode gating — `tui/src/util/mouse-mode.ts` (`BURIN_TUI_NO_MOUSE` >
//!   `BURIN_TUI_MOUSE` > config; crossterm emits the DECSET sequences).
//! - OSC-8 hyperlinks — live detection delegates to `supports-hyperlinks`; the
//!   pure env helper mirrors that crate for tests and render helpers.
//! - Synchronized output (DECSET 2026) gating — `tui/src/util/ink-sync-output.ts`.
//!
//! Pure logic only: every detector takes the environment + TTY-ness as
//! arguments so it is deterministic and testable. The live wiring reads the
//! process environment via the `*_from_env` convenience wrappers.

use std::collections::HashMap;

use ratatui::style::Color;
use supports_color as supports_color_crate;
use supports_hyperlinks as supports_hyperlinks_crate;

/// Color depth the terminal can render, mirroring the TS `ColorProfile` union.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ColorProfile {
    /// 24-bit direct color (`Color::Rgb` passes through unchanged).
    #[default]
    TrueColor,
    /// 8-bit indexed (the xterm 256-color cube + grayscale ramp).
    Ansi256,
    /// The 16 ANSI named colors.
    Ansi16,
    /// No color — styling falls back to the terminal default foreground.
    Mono,
}

/// A read-only view of the process environment. The TUI passes the real
/// `std::env::vars()` snapshot; tests build a literal map.
pub type Env = HashMap<String, String>;

/// Snapshot the process environment into an [`Env`] map.
pub fn process_env() -> Env {
    std::env::vars().collect()
}

fn env_get<'a>(env: &'a Env, key: &str) -> Option<&'a str> {
    env.get(key).map(String::as_str)
}

// --- Color profile detection ------------------------------------------------

/// Resolve the active [`ColorProfile`] from the environment, mirroring
/// `resolveColorProfile` in `color-profile.ts`.
///
/// Precedence:
///   1. `BURIN_TUI_COLOR_PROFILE` explicit override (#1424).
///   2. `NO_COLOR` set, or `TERM` is `dumb`/`vt100` → [`ColorProfile::Mono`].
///   3. A truecolor hint (`COLORTERM`, `TERM`, `WT_SESSION`, `TERM_PROGRAM`).
///   4. `TERM` contains `256color` → [`ColorProfile::Ansi256`].
///   5. tmux + `screen*` TERM → [`ColorProfile::Ansi16`].
///   6. Otherwise default to [`ColorProfile::Ansi16`] (the TS code's final
///      fallback; Node's `getColorDepth` probe has no portable Rust analogue,
///      so we land on the same conservative floor it returns for unknown TTYs).
pub fn resolve_color_profile(env: &Env) -> ColorProfile {
    if let Some(profile) = env_get(env, "BURIN_TUI_COLOR_PROFILE").and_then(parse_color_profile) {
        return profile;
    }

    let term = env_get(env, "TERM").unwrap_or("").to_ascii_lowercase();
    if env.contains_key("NO_COLOR") || term == "dumb" || term == "vt100" {
        return ColorProfile::Mono;
    }

    if has_truecolor_hint(env, &term) {
        return ColorProfile::TrueColor;
    }

    if term.contains("256color") {
        return ColorProfile::Ansi256;
    }

    if env.contains_key("TMUX") && term.starts_with("screen") {
        return ColorProfile::Ansi16;
    }

    ColorProfile::Ansi16
}

/// Convenience wrapper that reads the live process environment. Burin's
/// explicit color-profile override wins; otherwise detection is delegated to
/// `supports-color` so the production TUI tracks terminal ecosystem updates
/// from the maintained crate.
pub fn resolve_color_profile_from_env() -> ColorProfile {
    let env = process_env();
    env_get(&env, "BURIN_TUI_COLOR_PROFILE")
        .and_then(parse_color_profile)
        .unwrap_or_else(|| {
            color_profile_from_support(supports_color_crate::on(
                supports_color_crate::Stream::Stdout,
            ))
        })
}

fn color_profile_from_support(level: Option<supports_color_crate::ColorLevel>) -> ColorProfile {
    let Some(level) = level else {
        return ColorProfile::Mono;
    };
    if level.has_16m {
        ColorProfile::TrueColor
    } else if level.has_256 {
        ColorProfile::Ansi256
    } else if level.has_basic {
        ColorProfile::Ansi16
    } else {
        ColorProfile::Mono
    }
}

/// Parse a `BURIN_TUI_COLOR_PROFILE` value, accepting the same aliases as the
/// TS `parseColorProfile`.
fn parse_color_profile(value: &str) -> Option<ColorProfile> {
    match value.trim().to_ascii_lowercase().as_str() {
        "truecolor" | "true-colour" | "true-color" | "24bit" | "24-bit" | "16m" => {
            Some(ColorProfile::TrueColor)
        }
        "256" | "256color" | "256-color" | "8bit" | "8-bit" => Some(ColorProfile::Ansi256),
        "16" | "ansi" | "ansi16" | "16color" | "16-color" => Some(ColorProfile::Ansi16),
        "mono" | "monochrome" | "none" | "0" => Some(ColorProfile::Mono),
        _ => None,
    }
}

fn has_truecolor_hint(env: &Env, term: &str) -> bool {
    let color_term = env_get(env, "COLORTERM").unwrap_or("").to_ascii_lowercase();
    let term_program = env_get(env, "TERM_PROGRAM")
        .unwrap_or("")
        .to_ascii_lowercase();
    color_term.contains("truecolor")
        || color_term.contains("24bit")
        || term.contains("truecolor")
        || term.contains("24bit")
        || term.contains("direct")
        || env.contains_key("WT_SESSION")
        || term_program == burin_tui_util::localization::translate("wezterm")
        || term_program == burin_tui_util::localization::translate("iterm.app")
}

// --- Color downsampling ------------------------------------------------------

/// The xterm 256-color cube axis levels (shared with `nearestAnsi256`).
const COLOR_CUBE_LEVELS: [u8; 6] = [0, 95, 135, 175, 215, 255];

/// The 16 ANSI named colors and their representative RGB, ported verbatim from
/// `ANSI_16_COLORS` in `color-profile.ts`. The index is the standard ANSI
/// palette index, which is also the ratatui `Color::Indexed` value.
const ANSI_16_COLORS: [(Color, [u8; 3]); 16] = [
    (Color::Black, [0, 0, 0]),
    (Color::Red, [128, 0, 0]),
    (Color::Green, [0, 128, 0]),
    (Color::Yellow, [128, 128, 0]),
    (Color::Blue, [0, 0, 128]),
    (Color::Magenta, [128, 0, 128]),
    (Color::Cyan, [0, 128, 128]),
    (Color::Gray, [192, 192, 192]),
    (Color::DarkGray, [128, 128, 128]),
    (Color::LightRed, [255, 0, 0]),
    (Color::LightGreen, [0, 255, 0]),
    (Color::LightYellow, [255, 255, 0]),
    (Color::LightBlue, [0, 0, 255]),
    (Color::LightMagenta, [255, 0, 255]),
    (Color::LightCyan, [0, 255, 255]),
    (Color::White, [255, 255, 255]),
];

/// Downsample a ratatui [`Color`] to the active [`ColorProfile`].
///
/// Mirrors `downsampleColor` in `color-profile.ts`, operating on ratatui's
/// `Color` instead of hex strings:
///   - [`ColorProfile::Mono`] → [`Color::Reset`] (the terminal default; the TS
///     code returns `""`, which Ink renders as "no color override").
///   - [`ColorProfile::TrueColor`] → unchanged.
///   - [`ColorProfile::Ansi256`] → nearest cube/grayscale index as
///     [`Color::Indexed`].
///   - [`ColorProfile::Ansi16`] → nearest of the 16 named colors.
///
/// Already-indexed/named colors pass through under 256/16 (they are already at
/// or below the target depth); only `Color::Rgb` is quantized.
pub fn downsample(color: Color, profile: ColorProfile) -> Color {
    match profile {
        ColorProfile::Mono => Color::Reset,
        ColorProfile::TrueColor => color,
        ColorProfile::Ansi256 => match color {
            Color::Rgb(r, g, b) => Color::Indexed(nearest_ansi256([r, g, b])),
            other => other,
        },
        ColorProfile::Ansi16 => match color {
            Color::Rgb(r, g, b) => nearest_ansi16([r, g, b]),
            // An indexed color is already <= 256 colors but may exceed the
            // 16-color floor; map it through its RGB so the nearest named color
            // is chosen (matches the TS code degrading any input to a name).
            Color::Indexed(idx) => nearest_ansi16(indexed_to_rgb(idx)),
            other => other,
        },
    }
}

/// Project every color channel in a style onto the negotiated terminal depth.
/// Keeping this beside [`downsample`] prevents renderers with third-party color
/// sources (for example syntect) from quietly bypassing the profile contract.
pub fn downsample_style(
    mut style: ratatui::style::Style,
    profile: ColorProfile,
) -> ratatui::style::Style {
    style.fg = style.fg.map(|color| downsample(color, profile));
    style.bg = style.bg.map(|color| downsample(color, profile));
    style.underline_color = style
        .underline_color
        .map(|color| downsample(color, profile));
    style
}

fn color_distance(a: [u8; 3], b: [u8; 3]) -> u32 {
    let dr = a[0] as i32 - b[0] as i32;
    let dg = a[1] as i32 - b[1] as i32;
    let db = a[2] as i32 - b[2] as i32;
    (dr * dr + dg * dg + db * db) as u32
}

/// Nearest xterm 256-color index for `rgb`, scanning the 6×6×6 cube then the
/// 24-step grayscale ramp, identical to `nearestAnsi256`.
fn nearest_ansi256(rgb: [u8; 3]) -> u8 {
    let mut best_code: u8 = 16;
    let mut best_distance = u32::MAX;

    for (ri, &r) in COLOR_CUBE_LEVELS.iter().enumerate() {
        for (gi, &g) in COLOR_CUBE_LEVELS.iter().enumerate() {
            for (bi, &b) in COLOR_CUBE_LEVELS.iter().enumerate() {
                let code = 16 + 36 * ri + 6 * gi + bi;
                let distance = color_distance(rgb, [r, g, b]);
                if distance < best_distance {
                    best_code = code as u8;
                    best_distance = distance;
                }
            }
        }
    }

    for gray in 0..24u8 {
        let level = 8 + gray * 10;
        let distance = color_distance(rgb, [level, level, level]);
        if distance < best_distance {
            best_code = 232 + gray;
            best_distance = distance;
        }
    }

    best_code
}

/// Nearest of the 16 ANSI named colors for `rgb`, identical to `nearestAnsi16`.
fn nearest_ansi16(rgb: [u8; 3]) -> Color {
    let mut best = Color::White;
    let mut best_distance = u32::MAX;
    for (color, candidate) in ANSI_16_COLORS {
        let distance = color_distance(rgb, candidate);
        if distance < best_distance {
            best = color;
            best_distance = distance;
        }
    }
    best
}

/// Reconstruct an approximate RGB for an xterm 256-color index so an indexed
/// color can be re-quantized down to the 16-color floor.
fn indexed_to_rgb(idx: u8) -> [u8; 3] {
    match idx {
        0..=15 => ANSI_16_COLORS[idx as usize].1,
        16..=231 => {
            let c = idx - 16;
            let r = COLOR_CUBE_LEVELS[(c / 36) as usize];
            let g = COLOR_CUBE_LEVELS[((c % 36) / 6) as usize];
            let b = COLOR_CUBE_LEVELS[(c % 6) as usize];
            [r, g, b]
        }
        _ => {
            let level = 8 + (idx - 232) * 10;
            [level, level, level]
        }
    }
}

// --- Kitty keyboard protocol -------------------------------------------------

/// True when the Kitty keyboard protocol should be pushed, mirroring
/// `shouldEnableKittyKeyboardProtocol` in `kitty-keyboard.ts`:
/// off when `BURIN_KITTY_KEYBOARD=0` or `TERM=dumb`, otherwise requires a TTY
/// on both stdin and stdout.
pub fn should_enable_kitty_keyboard(env: &Env, stdin_is_tty: bool, stdout_is_tty: bool) -> bool {
    if env_get(env, "BURIN_KITTY_KEYBOARD") == Some("0") {
        return false;
    }
    if env_get(env, "TERM") == Some("dumb") {
        return false;
    }
    stdin_is_tty && stdout_is_tty
}

/// The Kitty modifier flags decoded from a CSI-u modifier field, mirroring
/// `decodeKittyModifiers`. The encoded value is `(mask + 1)`; we subtract 1 and
/// read the bits.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct KittyModifiers {
    pub shift: bool,
    pub alt: bool,
    pub ctrl: bool,
    pub super_: bool,
    pub hyper: bool,
    pub meta: bool,
    pub caps_lock: bool,
    pub num_lock: bool,
}

/// Decode a CSI-u modifier field (`value`, the raw `1`-based number) into the
/// individual modifier bits. `None`/`0` → no modifiers (mask 0).
pub fn decode_kitty_modifiers(value: Option<u32>) -> KittyModifiers {
    let mask = value.unwrap_or(1).saturating_sub(1);
    KittyModifiers {
        shift: mask & 1 != 0,
        alt: mask & 2 != 0,
        ctrl: mask & 4 != 0,
        super_: mask & 8 != 0,
        hyper: mask & 16 != 0,
        meta: mask & 32 != 0,
        caps_lock: mask & 64 != 0,
        num_lock: mask & 128 != 0,
    }
}

/// A decoded Kitty keyboard event, mirroring the fields of the TS
/// `KittyKeyboardEvent` that the dispatcher consumes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct KittyKeyEvent {
    pub key_code: u32,
    pub modifiers: KittyModifiers,
}

/// Parse a raw CSI-u escape sequence (`\x1b[<code>;<mods>u`) into a
/// [`KittyKeyEvent`], mirroring `parseCsiU`. Returns `None` for anything that
/// is not a well-formed CSI-u sequence. crossterm decodes these natively when
/// the protocol is enabled; this decoder exists for tests and for raw bytes the
/// terminal forwards before the protocol negotiation settles.
pub fn parse_kitty_csi_u(input: &str) -> Option<KittyKeyEvent> {
    let body = input.strip_prefix("\x1b[")?.strip_suffix('u')?;
    // Drop any sub-parameters after `:` in each `;`-separated field, and only
    // read the first two fields (key code, modifiers) like the TS regex.
    let mut fields = body.split(';');
    let code_field = fields.next()?;
    let key_code: u32 = code_field.split(':').next()?.parse().ok()?;
    let modifiers = match fields.next() {
        Some(mods_field) => {
            let raw = mods_field.split(':').next()?;
            decode_kitty_modifiers(raw.parse().ok())
        }
        None => decode_kitty_modifiers(None),
    };
    Some(KittyKeyEvent {
        key_code,
        modifiers,
    })
}

// --- Mouse mode --------------------------------------------------------------

/// True when mouse tracking should be enabled, mirroring `shouldEnableMouseMode`
/// in `mouse-mode.ts`. Precedence: `BURIN_TUI_NO_MOUSE` (force off) >
/// `BURIN_TUI_MOUSE` (env force on/off) > `config_enabled` (the persisted
/// `tui.mouse` choice, which [`crate::mouse_mode::load_mouse_config`] reads as
/// on when absent). Always off when `TERM=dumb` or not a TTY.
pub fn should_enable_mouse(
    env: &Env,
    config_enabled: bool,
    stdin_is_tty: bool,
    stdout_is_tty: bool,
) -> bool {
    if matches!(env_get(env, "BURIN_TUI_NO_MOUSE"), Some("1") | Some("true")) {
        return false;
    }
    let wants_on = match env_get(env, "BURIN_TUI_MOUSE") {
        Some("1") | Some("true") | Some("on") => true,
        Some("0") | Some("false") | Some("off") => false,
        _ => config_enabled,
    };
    if !wants_on {
        return false;
    }
    if env_get(env, "TERM") == Some("dumb") {
        return false;
    }
    stdin_is_tty && stdout_is_tty
}

// --- Synchronized output -----------------------------------------------------

/// True when DECSET 2026 (synchronized output) should be wrapped around frames,
/// mirroring `isSyncOutputEnabled` in `ink-sync-output.ts`: `BURIN_TUI_SYNC_OUTPUT`
/// overrides; otherwise on for an interactive TTY outside CI.
pub fn should_enable_sync_output(env: &Env, stdout_is_tty: bool) -> bool {
    match env_get(env, "BURIN_TUI_SYNC_OUTPUT") {
        Some("0") | Some("false") => return false,
        Some("1") | Some("true") => return true,
        _ => {}
    }
    if !stdout_is_tty {
        return false;
    }
    if env.contains_key("CI") {
        return false;
    }
    true
}

/// DECSET 2026 begin marker (atomic frame flip).
pub const SYNC_BEGIN: &str = "\x1b[?2026h";
/// DECSET 2026 end marker.
pub const SYNC_END: &str = "\x1b[?2026l";

// --- OSC-8 hyperlinks --------------------------------------------------------

/// True when OSC-8 hyperlinks should be emitted for a supplied environment.
/// This mirrors the `supports-hyperlinks` crate so tests and pure helpers can
/// stay deterministic while the live process path calls the crate directly.
pub fn supports_hyperlinks(env: &Env) -> bool {
    if let Some(force) = env_get(env, "FORCE_HYPERLINK") {
        return force.trim() != "0";
    }
    if env.contains_key("DOMTERM") {
        return true;
    }
    if env_get(env, "VTE_VERSION")
        .and_then(|version| version.parse::<u32>().ok())
        .is_some_and(|version| version >= 5000)
    {
        return true;
    }
    if matches!(
        env_get(env, "TERM_PROGRAM"),
        Some("Hyper" | "iTerm.app" | "terminology" | "WezTerm" | "vscode" | "ghostty" | "zed")
    ) {
        return true;
    }
    if matches!(
        env_get(env, "TERM"),
        Some("xterm-kitty" | "alacritty" | "alacritty-direct")
    ) {
        return true;
    }
    if matches!(env_get(env, "COLORTERM"), Some("xfce4-terminal")) {
        return true;
    }
    env.contains_key("WT_SESSION") || env.contains_key("KONSOLE_VERSION")
}

/// True when OSC-8 hyperlinks should be emitted for the live stdout stream.
pub fn supports_hyperlinks_from_env() -> bool {
    supports_hyperlinks_crate::on(supports_hyperlinks_crate::Stream::Stdout)
}

/// Build an OSC-8 hyperlink escape sequence wrapping `label` with `url`,
/// mirroring `osc8`. Uses the BEL-less `ST` (`ESC \`) terminator for the widest
/// compatibility. `id` groups links across rewraps when supplied.
///
/// Do **not** put the result into a ratatui [`Span`] — 0.30 strips control
/// characters from span content. For TUI buffers, paint via
/// [`crate::hyperlink::paint_osc8_on_cells`] after the label is laid out.
pub fn osc8(label: &str, url: &str, id: Option<&str>) -> String {
    let id_param = id.map(|v| format!("id={v}")).unwrap_or_default();
    format!("\x1b]8;{id_param};{url}\x1b\\{label}\x1b]8;;\x1b\\")
}

/// Plain-text fallback for non-supporting terminals / machine-readable logs,
/// mirroring `plainLink`.
pub fn plain_link(label: &str, url: &str) -> String {
    format!("{label} ({url})")
}

/// Emit an OSC-8 hyperlink when the terminal supports it, else a plain-text
/// fallback, mirroring `renderLink`.
pub fn render_link(env: &Env, label: &str, url: &str, id: Option<&str>) -> String {
    if supports_hyperlinks(env) {
        osc8(label, url, id)
    } else {
        plain_link(label, url)
    }
}

// --- Aggregate capability snapshot ------------------------------------------

/// The negotiated terminal capabilities for one TUI session, resolved once at
/// startup. The live wiring builds this from the process environment + real
/// TTY-ness; the renderer reads [`TerminalCapabilities::color_profile`] to
/// downsample, and `app/src/main.rs` reads the boolean gates to decide which
/// terminal modes to enable.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TerminalCapabilities {
    pub color_profile: ColorProfile,
    pub kitty_keyboard: bool,
    pub mouse: bool,
    pub sync_output: bool,
    pub hyperlinks: bool,
}

impl TerminalCapabilities {
    /// Detect all capabilities from an explicit environment + TTY-ness +
    /// persisted mouse-config flag. Deterministic and testable.
    pub fn detect(
        env: &Env,
        config_mouse_enabled: bool,
        stdin_is_tty: bool,
        stdout_is_tty: bool,
    ) -> Self {
        Self {
            color_profile: resolve_color_profile(env),
            kitty_keyboard: should_enable_kitty_keyboard(env, stdin_is_tty, stdout_is_tty),
            mouse: should_enable_mouse(env, config_mouse_enabled, stdin_is_tty, stdout_is_tty),
            sync_output: should_enable_sync_output(env, stdout_is_tty),
            hyperlinks: supports_hyperlinks(env),
        }
    }

    /// Detect from the live process environment + real stdio TTY-ness. Mouse
    /// follows the persisted `tui.mouse` choice (`/mouse on|off`), which is on
    /// until the user says otherwise so wheel input scrolls Burin's transcript
    /// instead of leaking through to the embedding terminal's shell history.
    /// `BURIN_TUI_NO_MOUSE=1` remains the explicit escape hatch.
    pub fn from_process() -> Self {
        use std::io::IsTerminal;
        let env = process_env();
        let stdin_is_tty = std::io::stdin().is_terminal();
        let stdout_is_tty = std::io::stdout().is_terminal();
        let config_mouse = crate::mouse_mode::load_mouse_config(None);
        Self::detect(&env, config_mouse, stdin_is_tty, stdout_is_tty).with_process_capabilities()
    }

    /// Whether this terminal can capture the mouse at all, ignoring the
    /// persisted preference: a TTY that is not `TERM=dumb` and has no env
    /// force-off. `/mouse on` in a session where this is false can only save
    /// the preference, not turn capture on.
    pub fn mouse_available_from_process() -> bool {
        use std::io::IsTerminal;
        should_enable_mouse(
            &process_env(),
            true,
            std::io::stdin().is_terminal(),
            std::io::stdout().is_terminal(),
        )
    }

    /// Downsample `color` to this session's color profile.
    pub fn downsample(&self, color: Color) -> Color {
        downsample(color, self.color_profile)
    }
}

impl TerminalCapabilities {
    fn with_process_capabilities(mut self) -> Self {
        self.color_profile = resolve_color_profile_from_env();
        self.hyperlinks = supports_hyperlinks_from_env();
        self
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn env(pairs: &[(&str, &str)]) -> Env {
        pairs
            .iter()
            .map(|(k, v)| ((*k).to_string(), (*v).to_string()))
            .collect()
    }

    // --- color profile detection --------------------------------------------

    #[test]
    fn explicit_override_wins() {
        assert_eq!(
            resolve_color_profile(&env(&[
                ("BURIN_TUI_COLOR_PROFILE", "256"),
                ("COLORTERM", "truecolor"),
            ])),
            ColorProfile::Ansi256
        );
        assert_eq!(
            resolve_color_profile(&env(&[("BURIN_TUI_COLOR_PROFILE", "mono")])),
            ColorProfile::Mono
        );
        assert_eq!(
            resolve_color_profile(&env(&[("BURIN_TUI_COLOR_PROFILE", "24bit")])),
            ColorProfile::TrueColor
        );
        assert_eq!(
            resolve_color_profile(&env(&[("BURIN_TUI_COLOR_PROFILE", "ansi")])),
            ColorProfile::Ansi16
        );
    }

    #[test]
    fn no_color_and_dumb_force_mono() {
        assert_eq!(
            resolve_color_profile(&env(&[("NO_COLOR", "1"), ("COLORTERM", "truecolor")])),
            ColorProfile::Mono
        );
        assert_eq!(
            resolve_color_profile(&env(&[("TERM", "dumb")])),
            ColorProfile::Mono
        );
        assert_eq!(
            resolve_color_profile(&env(&[("TERM", "vt100")])),
            ColorProfile::Mono
        );
    }

    #[test]
    fn truecolor_hints() {
        assert_eq!(
            resolve_color_profile(&env(&[("COLORTERM", "truecolor")])),
            ColorProfile::TrueColor
        );
        assert_eq!(
            resolve_color_profile(&env(&[("WT_SESSION", "abc")])),
            ColorProfile::TrueColor
        );
        assert_eq!(
            resolve_color_profile(&env(&[("TERM_PROGRAM", "iTerm.app")])),
            ColorProfile::TrueColor
        );
        assert_eq!(
            resolve_color_profile(&env(&[("TERM", "xterm-direct")])),
            ColorProfile::TrueColor
        );
    }

    #[test]
    fn term_256_and_fallbacks() {
        assert_eq!(
            resolve_color_profile(&env(&[("TERM", "xterm-256color")])),
            ColorProfile::Ansi256
        );
        assert_eq!(
            resolve_color_profile(&env(&[("TMUX", "/tmp/x"), ("TERM", "screen")])),
            ColorProfile::Ansi16
        );
        // Unknown TERM → conservative 16-color floor.
        assert_eq!(
            resolve_color_profile(&env(&[("TERM", "xterm")])),
            ColorProfile::Ansi16
        );
        assert_eq!(resolve_color_profile(&env(&[])), ColorProfile::Ansi16);
    }

    // --- downsampling steps --------------------------------------------------

    #[test]
    fn truecolor_passthrough() {
        let c = Color::Rgb(0x67, 0xe8, 0xf9);
        assert_eq!(downsample(c, ColorProfile::TrueColor), c);
    }

    #[test]
    fn mono_resets() {
        assert_eq!(
            downsample(Color::Rgb(0x12, 0x34, 0x56), ColorProfile::Mono),
            Color::Reset
        );
    }

    #[test]
    fn mono_style_resets_every_color_channel_without_dropping_modifiers() {
        let style = ratatui::style::Style::default()
            .fg(Color::Rgb(1, 2, 3))
            .bg(Color::Rgb(4, 5, 6))
            .underline_color(Color::Rgb(7, 8, 9))
            .add_modifier(ratatui::style::Modifier::BOLD);
        let projected = downsample_style(style, ColorProfile::Mono);

        assert_eq!(projected.fg, Some(Color::Reset));
        assert_eq!(projected.bg, Some(Color::Reset));
        assert_eq!(projected.underline_color, Some(Color::Reset));
        assert!(projected
            .add_modifier
            .contains(ratatui::style::Modifier::BOLD));
    }

    #[test]
    fn ansi256_quantizes_rgb_to_index() {
        // Pure white maps to the top cube corner (index 231).
        assert_eq!(
            downsample(Color::Rgb(255, 255, 255), ColorProfile::Ansi256),
            Color::Indexed(231)
        );
        // Pure black maps to the cube origin (index 16).
        assert_eq!(
            downsample(Color::Rgb(0, 0, 0), ColorProfile::Ansi256),
            Color::Indexed(16)
        );
    }

    #[test]
    fn ansi256_uses_grayscale_ramp_for_near_gray() {
        // A mid gray (#808080 = 128) is closer to a grayscale-ramp step than to
        // any cube level, so it lands in the 232..=255 range.
        let Color::Indexed(idx) = downsample(Color::Rgb(128, 128, 128), ColorProfile::Ansi256)
        else {
            panic!("expected an indexed color");
        };
        assert!(
            (232..=255).contains(&idx),
            "expected grayscale ramp, got {idx}"
        );
    }

    #[test]
    fn ansi16_picks_nearest_named() {
        assert_eq!(
            downsample(Color::Rgb(250, 5, 5), ColorProfile::Ansi16),
            Color::LightRed
        );
        assert_eq!(
            downsample(Color::Rgb(5, 5, 5), ColorProfile::Ansi16),
            Color::Black
        );
        assert_eq!(
            downsample(Color::Rgb(250, 250, 250), ColorProfile::Ansi16),
            Color::White
        );
    }

    #[test]
    fn ansi16_passes_through_indexed_via_rgb() {
        // Index 231 (cube white) degrades to the nearest named White.
        assert_eq!(
            downsample(Color::Indexed(231), ColorProfile::Ansi16),
            Color::White
        );
    }

    #[test]
    fn non_rgb_passthrough_under_256() {
        assert_eq!(
            downsample(Color::Indexed(42), ColorProfile::Ansi256),
            Color::Indexed(42)
        );
        assert_eq!(downsample(Color::Green, ColorProfile::Ansi16), Color::Green);
    }

    // --- kitty keyboard ------------------------------------------------------

    #[test]
    fn kitty_enable_gating() {
        assert!(should_enable_kitty_keyboard(&env(&[]), true, true));
        assert!(!should_enable_kitty_keyboard(&env(&[]), false, true));
        assert!(!should_enable_kitty_keyboard(&env(&[]), true, false));
        assert!(!should_enable_kitty_keyboard(
            &env(&[("BURIN_KITTY_KEYBOARD", "0")]),
            true,
            true
        ));
        assert!(!should_enable_kitty_keyboard(
            &env(&[("TERM", "dumb")]),
            true,
            true
        ));
    }

    #[test]
    fn kitty_modifier_decode() {
        // No modifier field → all false.
        assert_eq!(decode_kitty_modifiers(None), KittyModifiers::default());
        assert_eq!(decode_kitty_modifiers(Some(1)), KittyModifiers::default());
        // value 2 → mask 1 → shift.
        assert!(decode_kitty_modifiers(Some(2)).shift);
        // value 5 → mask 4 → ctrl.
        assert!(decode_kitty_modifiers(Some(5)).ctrl);
        // value 4 → mask 3 → shift + alt.
        let m = decode_kitty_modifiers(Some(4));
        assert!(m.shift && m.alt && !m.ctrl);
    }

    #[test]
    fn kitty_csi_u_parse() {
        // Ctrl+C: code 99 ('c'), modifier value 5 (ctrl).
        let ev = parse_kitty_csi_u("\x1b[99;5u").unwrap();
        assert_eq!(ev.key_code, 99);
        assert!(ev.modifiers.ctrl);
        // No modifier field → plain key.
        let ev = parse_kitty_csi_u("\x1b[27u").unwrap();
        assert_eq!(ev.key_code, 27);
        assert_eq!(ev.modifiers, KittyModifiers::default());
        // Sub-params after `:` are ignored on both fields.
        let ev = parse_kitty_csi_u("\x1b[97:65;2:3u").unwrap();
        assert_eq!(ev.key_code, 97);
        assert!(ev.modifiers.shift);
        // Non-CSI-u input rejected.
        assert!(parse_kitty_csi_u("hello").is_none());
        assert!(parse_kitty_csi_u("\x1b[1;2A").is_none());
    }

    // --- mouse mode ----------------------------------------------------------

    #[test]
    fn mouse_gating_precedence() {
        // NO_MOUSE trumps everything.
        assert!(!should_enable_mouse(
            &env(&[("BURIN_TUI_NO_MOUSE", "1"), ("BURIN_TUI_MOUSE", "1")]),
            true,
            true,
            true
        ));
        // Env force-on overrides config-off.
        assert!(should_enable_mouse(
            &env(&[("BURIN_TUI_MOUSE", "1")]),
            false,
            true,
            true
        ));
        // Env force-off overrides config-on.
        assert!(!should_enable_mouse(
            &env(&[("BURIN_TUI_MOUSE", "off")]),
            true,
            true,
            true
        ));
        // No env opinion → config decides.
        assert!(should_enable_mouse(&env(&[]), true, true, true));
        assert!(!should_enable_mouse(&env(&[]), false, true, true));
        // Default off, even with config-on, when not a TTY.
        assert!(!should_enable_mouse(&env(&[]), true, false, true));
        // dumb terminal never gets mouse.
        assert!(!should_enable_mouse(
            &env(&[("TERM", "dumb"), ("BURIN_TUI_MOUSE", "1")]),
            true,
            true,
            true
        ));
    }

    // --- sync output ---------------------------------------------------------

    #[test]
    fn sync_output_gating() {
        // Default on for an interactive TTY outside CI.
        assert!(should_enable_sync_output(&env(&[]), true));
        // Off when not a TTY.
        assert!(!should_enable_sync_output(&env(&[]), false));
        // Off under CI.
        assert!(!should_enable_sync_output(&env(&[("CI", "true")]), true));
        // Explicit override beats CI / TTY.
        assert!(should_enable_sync_output(
            &env(&[("BURIN_TUI_SYNC_OUTPUT", "1"), ("CI", "true")]),
            false
        ));
        assert!(!should_enable_sync_output(
            &env(&[("BURIN_TUI_SYNC_OUTPUT", "0")]),
            true
        ));
    }

    // --- hyperlinks ----------------------------------------------------------

    #[test]
    fn hyperlink_support_allow_list() {
        assert!(supports_hyperlinks(&env(&[("TERM_PROGRAM", "iTerm.app")])));
        assert!(supports_hyperlinks(&env(&[("TERM_PROGRAM", "WezTerm")])));
        assert!(supports_hyperlinks(&env(&[("TERM_PROGRAM", "vscode")])));
        assert!(supports_hyperlinks(&env(&[("TERM_PROGRAM", "ghostty")])));
        assert!(supports_hyperlinks(&env(&[("VTE_VERSION", "5000")])));
        assert!(supports_hyperlinks(&env(&[("FORCE_HYPERLINK", "1")])));
        assert!(supports_hyperlinks(&env(&[("WT_SESSION", "x")])));
        assert!(supports_hyperlinks(&env(&[("KONSOLE_VERSION", "240800")])));
        assert!(supports_hyperlinks(&env(&[("TERM", "xterm-kitty")])));
        assert!(supports_hyperlinks(&env(&[("TERM", "alacritty")])));
        assert!(supports_hyperlinks(&env(&[("TERM", "alacritty-direct")])));
        assert!(!supports_hyperlinks(&env(&[("TERM", "xterm")])));
        assert!(!supports_hyperlinks(&env(&[])));
        assert!(!supports_hyperlinks(&env(&[("FORCE_HYPERLINK", "0")])));
    }

    #[test]
    fn osc8_round_trip() {
        assert_eq!(
            osc8("Burin", "https://burincode.com", None),
            "\x1b]8;;https://burincode.com\x1b\\Burin\x1b]8;;\x1b\\"
        );
        assert_eq!(
            osc8("Burin", "https://burincode.com", Some("portal")),
            "\x1b]8;id=portal;https://burincode.com\x1b\\Burin\x1b]8;;\x1b\\"
        );
    }

    #[test]
    fn render_link_falls_back_to_plain() {
        assert_eq!(
            render_link(&env(&[]), "Burin", "https://burincode.com", None),
            "Burin (https://burincode.com)"
        );
        assert_eq!(
            render_link(
                &env(&[("TERM", "xterm-kitty")]),
                "Burin",
                "https://burincode.com",
                None
            ),
            osc8("Burin", "https://burincode.com", None)
        );
    }

    // --- aggregate -----------------------------------------------------------

    #[test]
    fn detect_aggregates_all_capabilities() {
        let caps = TerminalCapabilities::detect(
            &env(&[("COLORTERM", "truecolor"), ("TERM_PROGRAM", "WezTerm")]),
            false,
            true,
            true,
        );
        assert_eq!(caps.color_profile, ColorProfile::TrueColor);
        assert!(caps.kitty_keyboard);
        assert!(!caps.mouse); // config off, no env opinion
        assert!(caps.sync_output);
        assert!(caps.hyperlinks);
    }

    #[test]
    fn detect_non_tty_degrades() {
        let caps = TerminalCapabilities::detect(&env(&[]), true, false, false);
        assert!(!caps.kitty_keyboard);
        assert!(!caps.mouse);
        assert!(!caps.sync_output);
    }
}
