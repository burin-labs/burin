//! Unicode-aware fuzzy scoring backed by Helix's matcher.

use nucleo_matcher::pattern::{AtomKind, CaseMatching, Normalization, Pattern};
use nucleo_matcher::{Matcher, Utf32Str};

pub(crate) fn pattern(query: &str) -> Pattern {
    Pattern::new(
        query,
        CaseMatching::Ignore,
        Normalization::Smart,
        AtomKind::Fuzzy,
    )
}

pub(crate) fn fuzzy_text_score(
    candidate: &str,
    pattern: &Pattern,
    matcher: &mut Matcher,
) -> Option<u32> {
    let mut buffer = Vec::new();
    pattern.score(Utf32Str::new(candidate, &mut buffer), matcher)
}

#[cfg(test)]
mod tests {
    use super::*;
    use nucleo_matcher::Config;

    fn score(candidate: &str, query: &str) -> Option<u32> {
        let mut config = Config::DEFAULT;
        config.prefer_prefix = true;
        fuzzy_text_score(candidate, &pattern(query), &mut Matcher::new(config))
    }

    #[test]
    fn exact_and_prefix_rank_above_loose_subsequences() {
        let exact = score("model", "model").unwrap();
        let prefix = score("model-picker", "model").unwrap();
        let loose = score("mxoxdxexl", "model").unwrap();
        assert!(exact >= prefix);
        assert!(prefix > loose);
    }

    #[test]
    fn missing_characters_do_not_match() {
        assert_eq!(score("alpha", "zzz"), None);
    }

    #[test]
    fn matching_is_case_insensitive_and_unicode_normalized() {
        assert!(score("CAFÉ", "cafe").is_some());
    }
}
