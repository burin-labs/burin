//! Path-component spelling rules, separate from where things live on disk.
//!
//! `paths` answers "which directory", this module answers "is this string a
//! legal name and how is it spelled in a URL". They were one file until the
//! pipeline-root provenance work pushed it past the length ratchet, and the
//! split follows the seam that was already there.

/// Whether `value` is safe to use as a single path component.
///
/// The rule and its test vectors live in `spec/path-segment-vectors.json`, which
/// `burin-portal`'s `isSafePathSegment` also implements and tests against. One
/// specification, two implementations, and a shared vector table so they cannot
/// drift — a traversal guard that means two things on two surfaces is worse than
/// either meaning alone.
///
/// It is deliberately stricter than POSIX needs. A name legal on Linux but not
/// on Windows is a bug the first time the project is opened on the other
/// platform, and this product ships on both.
#[must_use]
pub fn is_safe_path_segment(value: &str) -> bool {
    /// Reserved on Windows whatever the extension: `con.txt` opens the console.
    const RESERVED_DEVICES: [&str; 22] = [
        "con", "prn", "aux", "nul", "com1", "com2", "com3", "com4", "com5", "com6", "com7", "com8",
        "com9", "lpt1", "lpt2", "lpt3", "lpt4", "lpt5", "lpt6", "lpt7", "lpt8", "lpt9",
    ];

    if value.is_empty() || value == "." || value == ".." {
        return false;
    }
    // Windows strips a trailing space or period, so the name written would not
    // be the name that was asked for.
    if value.ends_with(' ') || value.ends_with('.') {
        return false;
    }
    if value.chars().any(|c| {
        c <= '\u{1f}'
            || c == '\u{7f}'
            || matches!(c, '/' | '\\' | '<' | '>' | ':' | '"' | '|' | '?' | '*')
    }) {
        return false;
    }
    let stem = value
        .split('.')
        .next()
        .unwrap_or(value)
        .to_ascii_lowercase();
    !RESERVED_DEVICES.contains(&stem.as_str())
}

/// Percent-encode `value` so it is safe as one path or query component.
///
/// Keeps only RFC 3986 unreserved characters; everything else becomes `%XX`.
/// Session-share links and peer-message paths had each grown their own copy.
#[must_use]
pub fn encode_path_component(value: &str) -> String {
    let mut encoded = String::new();
    for byte in value.bytes() {
        let is_unreserved =
            byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~');
        if is_unreserved {
            encoded.push(byte as char);
        } else {
            encoded.push_str(&format!("%{byte:02X}"));
        }
    }
    encoded
}

#[cfg(test)]
mod safe_path_segment_tests {
    use super::is_safe_path_segment;

    /// Compiled in, so the vectors cannot go missing at runtime and a change to
    /// the spec rebuilds this test.
    const VECTORS: &str = include_str!("../../../../spec/path-segment-vectors.json");

    #[test]
    fn every_shared_vector_holds_on_this_surface() {
        let doc: serde_json::Value = serde_json::from_str(VECTORS).expect("vectors parse");
        let vectors = doc["vectors"].as_array().expect("vectors array");
        assert!(
            vectors.len() >= 39,
            "vector table shrank; that is a spec change"
        );

        for vector in vectors {
            let segment = vector["segment"].as_str().expect("segment");
            let expected = vector["safe"].as_bool().expect("safe");
            let why = vector["why"].as_str().unwrap_or("");
            assert_eq!(
                is_safe_path_segment(segment),
                expected,
                "{segment:?} should be {}: {why}",
                if expected { "safe" } else { "unsafe" }
            );
        }
    }
}
