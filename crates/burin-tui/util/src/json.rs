//! Safe typed getters over [`serde_json::Value`].
//!
//! The TUI parses JSON-RPC params and session-update payloads at several
//! boundaries. These helpers replace the `value.get(key).and_then(...)
//! .unwrap_or_default()` chains that were copy-pasted across crates with a
//! single, named, total accessor that never panics.

use serde_json::Value;

/// Borrow `value[key]` as a string slice, defaulting to `""` when the key is
/// missing or not a string.
///
/// ```
/// use serde_json::json;
/// use burin_tui_util::json::str_field;
/// let v = json!({ "name": "burin", "n": 3 });
/// assert_eq!(str_field(&v, "name"), "burin");
/// assert_eq!(str_field(&v, "n"), ""); // not a string
/// assert_eq!(str_field(&v, "missing"), "");
/// ```
pub fn str_field<'a>(value: &'a Value, key: &str) -> &'a str {
    value.get(key).and_then(Value::as_str).unwrap_or("")
}

/// Like [`str_field`], but returns an owned `String`. Convenient when the value
/// is stored into a struct that owns its strings.
///
/// ```
/// use serde_json::json;
/// use burin_tui_util::json::string_field;
/// let v = json!({ "name": "burin" });
/// assert_eq!(string_field(&v, "name"), "burin".to_string());
/// assert_eq!(string_field(&v, "missing"), String::new());
/// ```
pub fn string_field(value: &Value, key: &str) -> String {
    str_field(value, key).to_string()
}

/// Read `value[key]` as a bool, defaulting to `false` when the key is missing
/// or not a bool.
///
/// ```
/// use serde_json::json;
/// use burin_tui_util::json::bool_field;
/// let v = json!({ "ok": true, "n": 1 });
/// assert!(bool_field(&v, "ok"));
/// assert!(!bool_field(&v, "n")); // not a bool
/// assert!(!bool_field(&v, "missing"));
/// ```
pub fn bool_field(value: &Value, key: &str) -> bool {
    value.get(key).and_then(Value::as_bool).unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn str_field_handles_missing_and_wrong_type() {
        let v = json!({ "a": "x", "b": 1, "c": null });
        assert_eq!(str_field(&v, "a"), "x");
        assert_eq!(str_field(&v, "b"), "");
        assert_eq!(str_field(&v, "c"), "");
        assert_eq!(str_field(&v, "missing"), "");
        assert_eq!(str_field(&Value::Null, "a"), "");
    }

    #[test]
    fn string_field_owns_its_value() {
        let v = json!({ "a": "x" });
        let owned: String = string_field(&v, "a");
        assert_eq!(owned, "x");
        assert_eq!(string_field(&v, "missing"), String::new());
    }

    #[test]
    fn bool_field_handles_missing_and_wrong_type() {
        let v = json!({ "yes": true, "no": false, "num": 1 });
        assert!(bool_field(&v, "yes"));
        assert!(!bool_field(&v, "no"));
        assert!(!bool_field(&v, "num"));
        assert!(!bool_field(&v, "missing"));
    }
}
