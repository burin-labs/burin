//! The one owner of ISO-8601 UTC millisecond timestamps (`YYYY-MM-DDTHH:MM:SS.mmmZ`),
//! matching JS `new Date().toISOString()` and the Swift surface.

use time::format_description::well_known::Rfc3339;
use time::OffsetDateTime;

const EPOCH_ISO: &str = "1970-01-01T00:00:00.000Z";

/// Format unix milliseconds. A value outside the representable calendar range
/// (years -9999..=9999) yields the epoch string rather than panicking.
pub fn iso_from_millis(millis: i64) -> String {
    let Ok(date) = OffsetDateTime::from_unix_timestamp_nanos(i128::from(millis) * 1_000_000) else {
        return EPOCH_ISO.to_string();
    };
    if !(0..=9999).contains(&date.year()) {
        return EPOCH_ISO.to_string();
    }
    format!(
        "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}.{:03}Z",
        date.year(),
        u8::from(date.month()),
        date.day(),
        date.hour(),
        date.minute(),
        date.second(),
        date.millisecond()
    )
}

/// The current instant as `YYYY-MM-DDTHH:MM:SS.mmmZ`.
pub fn now_iso() -> String {
    iso_from_millis((OffsetDateTime::now_utc().unix_timestamp_nanos() / 1_000_000) as i64)
}

/// Parse an RFC 3339 timestamp to unix milliseconds. Returns `None` for
/// malformed input and impossible dates such as month 13.
pub fn parse_iso_millis(value: &str) -> Option<i64> {
    let date = OffsetDateTime::parse(value, &Rfc3339).ok()?;
    i64::try_from(date.unix_timestamp_nanos().div_euclid(1_000_000)).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trips_epoch_pre_epoch_and_leap_days() {
        for iso in [
            "1970-01-01T00:00:00.000Z",
            "1969-12-31T23:59:59.999Z",
            "1900-03-01T00:00:00.000Z",
            "2000-02-29T12:34:56.789Z",
            "2024-02-29T00:00:00.000Z",
        ] {
            let millis = parse_iso_millis(iso).unwrap_or_else(|| panic!("parse {iso}"));
            assert_eq!(iso_from_millis(millis), iso);
        }
        assert_eq!(iso_from_millis(-1), "1969-12-31T23:59:59.999Z");
        assert_eq!(parse_iso_millis("1900-02-29T00:00:00Z"), None);
        assert_eq!(parse_iso_millis("2026-13-01T00:00:00Z"), None);
        assert_eq!(parse_iso_millis("not a date"), None);
        assert!(now_iso().ends_with('Z'));
    }
}
