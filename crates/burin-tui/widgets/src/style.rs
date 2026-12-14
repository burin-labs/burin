//! Shared ratatui style tokens used by widgets and render surfaces.

use ratatui::style::{Color, Style};

/// Muted secondary text painted in a caller-supplied color — the one seam every
/// dim/secondary row goes through.
///
/// Callers pass the **resolved theme's** `subtle` role (`config.palette.subtle`
/// on the render path). There is deliberately no zero-argument variant and no
/// theme-neutral muted constant: this style feeds notice bodies,
/// `[notice]`/`[tool]`/… landmark tags, status-bar hints, the spend HUD figures,
/// and every overlay/settings field label, so a single color would have to
/// survive both resolved backgrounds at once. The three constants that tried
/// each failed:
///
/// | value | vs dark `#0b1020` | vs light `#f8fafc` |
/// | --- | --- | --- |
/// | `#808080` + `Modifier::DIM` | ~2:1 | — |
/// | `#8c95a5` (no DIM) | 6.27:1 | **2.88:1** |
/// | `#6d7984` (the balanced optimum) | 4.25:1 | 4.25:1 |
///
/// 4.25:1 is the ceiling, not a tuning miss: no single color clears the 4.5:1
/// WCAG AA floor against both `#0b1020` and `#f8fafc`, so a theme-neutral
/// constant provably cannot be accessible. The per-theme `subtle` role reaches
/// 9.39:1 (dark) and 7.24:1 (light), which is why the palette is now required
/// here rather than optional (bc#6322).
///
/// **No `Modifier::DIM`.** That SGR is roughly half brightness in most
/// terminals, so it would silently spend the headroom the `subtle` role just
/// bought and make the measured ratio a lie. Rows that want a quieter tier pick
/// a quieter *role*, which stays measurable.
pub fn dim_style_with(color: Color) -> Style {
    Style::default().fg(color)
}

/// WCAG relative luminance for a 24-bit color. `None` for terminal-indexed and
/// named colors, whose actual RGB is the terminal's to choose — contrast is not
/// knowable for those here.
pub fn relative_luminance(color: Color) -> Option<f64> {
    let Color::Rgb(red, green, blue) = color else {
        return None;
    };
    fn channel(value: u8) -> f64 {
        let value = f64::from(value) / 255.0;
        if value <= 0.040_45 {
            value / 12.92
        } else {
            ((value + 0.055) / 1.055).powf(2.4)
        }
    }
    Some(0.2126 * channel(red) + 0.7152 * channel(green) + 0.0722 * channel(blue))
}

/// WCAG contrast ratio between two 24-bit colors, from 1.0 (identical) to 21.0
/// (black on white). `None` when either side is not a 24-bit color.
///
/// Exposed so contrast floors can be asserted as tests against the real
/// palette backgrounds instead of eyeballed — see the WCAG AA floor tests in
/// the render crate, which owns the resolved palettes.
pub fn contrast_ratio(foreground: Color, background: Color) -> Option<f64> {
    let foreground = relative_luminance(foreground)?;
    let background = relative_luminance(background)?;
    let (lighter, darker) = if foreground >= background {
        (foreground, background)
    } else {
        (background, foreground)
    };
    Some((lighter + 0.05) / (darker + 0.05))
}

#[cfg(test)]
mod tests {
    use super::*;
    use ratatui::style::Modifier;

    #[test]
    fn contrast_ratio_matches_known_wcag_anchors() {
        let black = Color::Rgb(0, 0, 0);
        let white = Color::Rgb(255, 255, 255);
        // The two ends of the scale are fixed points of the WCAG formula.
        assert!((contrast_ratio(black, white).unwrap() - 21.0).abs() < 0.01);
        assert!((contrast_ratio(white, white).unwrap() - 1.0).abs() < 0.001);
        // Order must not matter.
        assert!(
            (contrast_ratio(black, white).unwrap() - contrast_ratio(white, black).unwrap()).abs()
                < 0.001
        );
    }

    #[test]
    fn contrast_ratio_is_unknowable_for_indexed_colors() {
        assert_eq!(contrast_ratio(Color::Indexed(8), Color::Rgb(0, 0, 0)), None);
        assert_eq!(contrast_ratio(Color::Rgb(0, 0, 0), Color::Reset), None);
    }

    #[test]
    fn dim_style_paints_the_supplied_color_with_no_dim_modifier() {
        // The DIM SGR is roughly half brightness in most terminals, which is
        // what crushed the old grey and would also crush the palette role that
        // replaced it. Keep it off this style so the measured contrast of the
        // supplied color is the contrast the terminal actually paints.
        let subtle = Color::Rgb(0xaa, 0xb8, 0xca);
        assert_eq!(dim_style_with(subtle).fg, Some(subtle));
        assert!(!dim_style_with(subtle).add_modifier.contains(Modifier::DIM));
    }
}
