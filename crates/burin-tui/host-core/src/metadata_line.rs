//! The one owner of inline metadata in Rust text surfaces.
//!
//! Running metadata such as `1,740 in, 130 out, 1 tool call` is joined with a
//! comma, never a glyph. Every TUI and headless call site joins its parts here
//! so the style cannot drift. The rule lives in `docs/design/separators.md`;
//! `pnpm run check:separators` fails a new middle dot in UI source.

/// Join non-empty parts with `, `. Empty and whitespace-only parts are skipped
/// so an absent field never leaves a dangling separator.
pub fn join_metadata<I, S>(parts: I) -> String
where
    I: IntoIterator<Item = S>,
    S: AsRef<str>,
{
    let mut out = String::new();
    for part in parts {
        let part = part.as_ref();
        if part.trim().is_empty() {
            continue;
        }
        if !out.is_empty() {
            out.push_str(", ");
        }
        out.push_str(part);
    }
    out
}

/// `1 tool call`, `2 tool calls`: the noun agrees with the count.
pub fn count_noun(count: u64, singular: &str) -> String {
    if count == 1 {
        format!("{count} {singular}")
    } else {
        format!("{count} {singular}s")
    }
}

/// Group digits in threes with commas: `1740` becomes `1,740`.
pub fn group_thousands(value: u64) -> String {
    let digits = value.to_string();
    let mut out = String::with_capacity(digits.len() + digits.len() / 3);
    for (i, ch) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i).is_multiple_of(3) {
            out.push(',');
        }
        out.push(ch);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn joins_with_commas_and_skips_empty_parts() {
        assert_eq!(join_metadata(["a", "", "  ", "b"]), "a, b");
        assert_eq!(join_metadata(Vec::<String>::new()), "");
    }

    #[test]
    fn nouns_agree_and_thousands_group() {
        assert_eq!(count_noun(1, "tool call"), "1 tool call");
        assert_eq!(count_noun(0, "tool call"), "0 tool calls");
        assert_eq!(group_thousands(999), "999");
        assert_eq!(group_thousands(1740), "1,740");
        assert_eq!(group_thousands(1_234_567), "1,234,567");
    }
}
