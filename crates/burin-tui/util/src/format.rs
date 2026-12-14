//! Shared human-readable size and count formatting for the Burin TUI.
//!
//! Several TUI surfaces independently grew their own `format_bytes` and
//! compact-count helpers that disagreed on labels (`KB`/`KiB`, `K`/`k`,
//! `M`/`m`) and on rounding. This module is the single owner so every surface
//! renders sizes and counts consistently.

/// Human-readable byte size with decimal-labeled binary units (KB = 1024 B),
/// matching the dominant TUI convention. Extends to GB.
pub fn format_bytes(bytes: u64) -> String {
    const UNITS: [&str; 3] = ["KB", "MB", "GB"];
    if bytes < 1024 {
        return format!("{bytes} B");
    }
    let mut value = bytes as f64 / 1024.0;
    let mut unit = 0;
    // Promote when one-decimal rounding would print `1024.0`.
    while unit + 1 < UNITS.len() && value >= 1023.95 {
        value /= 1024.0;
        unit += 1;
    }
    format!("{value:.1} {}", UNITS[unit])
}

/// Compact count such as a token total or context window: `950`, `1.5k`,
/// `128k`, `1M`. One decimal below 100 of a unit, whole numbers above, and a
/// value that would round to `1000k` is promoted to `1M`.
pub fn compact_count(value: u64) -> String {
    const UNITS: [&str; 3] = ["k", "M", "B"];
    if value < 1_000 {
        return value.to_string();
    }
    let mut scaled = value as f64 / 1_000.0;
    let mut unit = 0;
    while unit + 1 < UNITS.len() && scaled >= 999.5 {
        scaled /= 1_000.0;
        unit += 1;
    }
    let text = if scaled >= 99.95 {
        format!("{scaled:.0}")
    } else {
        format!("{scaled:.1}")
    };
    format!(
        "{}{}",
        text.strip_suffix(".0").unwrap_or(&text),
        UNITS[unit]
    )
}

#[cfg(test)]
mod tests {
    use super::{compact_count, format_bytes};

    #[test]
    fn compact_count_rounds_before_choosing_the_unit() {
        assert_eq!(compact_count(950), "950");
        assert_eq!(compact_count(1_000), "1k");
        assert_eq!(compact_count(1_500), "1.5k");
        assert_eq!(compact_count(99_960), "100k");
        assert_eq!(compact_count(262_144), "262k");
        assert_eq!(compact_count(999_999), "1M");
        assert_eq!(compact_count(1_048_576), "1M");
        assert_eq!(compact_count(1_500_000), "1.5M");
    }

    #[test]
    fn formats_byte_boundaries() {
        assert_eq!(format_bytes(0), "0 B");
        assert_eq!(format_bytes(1023), "1023 B");
        assert_eq!(format_bytes(1024), "1.0 KB");
    }

    #[test]
    fn formats_larger_units() {
        assert_eq!(format_bytes(1024 * 1024), "1.0 MB");
        assert_eq!(format_bytes(1024 * 1024 * 1024), "1.0 GB");
        // Rounds to 1024.0 KB without promotion.
        assert_eq!(format_bytes(1024 * 1024 - 1), "1.0 MB");
    }
}
