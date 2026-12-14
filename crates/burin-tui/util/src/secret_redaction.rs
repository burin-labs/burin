//! Lightweight secret-value redaction for local text persisted by TUI helpers.
//!
//! Standalone secret-token detection is sourced from the canonical
//! [`harn_secret_catalog`] catalog — the same single source of truth the Harn
//! runtime's redaction and `secret_scan` paths use — so there is no separate
//! hand-maintained token list to drift. The keyword-assignment and URL
//! (userinfo + sensitive query-param) arms below are structural redactions Harn
//! does not perform, and stay local.

use std::sync::LazyLock;

use regex::Regex;
use serde_json::Value;

const REPLACEMENT: &str = "[redacted]";

/// Canonical self-identifying secret token patterns, compiled once from the
/// shared catalog. Only `high`-precision specs are used here: they are
/// self-identifying token shapes (provider prefix + charset + length, or a
/// delimited key block) safe to match anywhere in free text. The catalog's
/// `heuristic` keyword/context patterns are intentionally excluded — the
/// keyword-assignment arm below already covers assignment context with broader,
/// Burin-specific matching.
static SECRET_TOKEN_PATTERNS: LazyLock<Vec<Regex>> = LazyLock::new(|| {
    harn_secret_catalog::DEFAULT_SECRET_PATTERN_SPECS
        .iter()
        .filter(|spec| spec.precision == harn_secret_catalog::PRECISION_HIGH)
        .map(|spec| {
            Regex::new(spec.regex)
                .unwrap_or_else(|error| panic!("invalid {} secret regex: {error}", spec.detector))
        })
        .collect()
});
const SECRET_MARKERS: &[&str] = &[
    "api_key",
    "api-key",
    "apikey",
    "authorization",
    "token",
    "password",
    "secret",
    "credential",
];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct RedactionRange {
    start: usize,
    end: usize,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct UrlSpan {
    start: usize,
    end: usize,
}

/// Redact high-confidence credential values while preserving surrounding text.
pub fn redact_secret_values(text: &str) -> String {
    let mut ranges = Vec::new();
    let url_spans = collect_url_secret_ranges(text, &mut ranges);
    collect_secret_assignment_ranges(text, &mut ranges, &url_spans);
    collect_secret_token_ranges(text, &mut ranges);
    replace_ranges(text, ranges)
}

/// Whether `text` holds a self-identifying token from the shared catalog.
pub fn contains_secret_token(text: &str) -> bool {
    SECRET_TOKEN_PATTERNS
        .iter()
        .any(|pattern| pattern.is_match(text))
}

/// Redact secret-shaped values in arbitrary text before it is persisted or sent
/// back to the model as context.
pub fn redact_secrets_in_text(text: &str) -> String {
    redact_secret_values(text)
}

/// Redact secret-shaped values anywhere in a structured JSON payload while
/// preserving its shape. Serializing once lets the same assignment, URL, and
/// canonical token rules protect both object keys and string leaves without a
/// second JSON-specific secret catalog.
pub fn redact_secrets_in_value(value: &Value) -> Value {
    let text = serde_json::to_string(value).unwrap_or_else(|_| value.to_string());
    let redacted = redact_secrets_in_text(&text);
    serde_json::from_str(&redacted).unwrap_or(Value::String(redacted))
}

fn collect_secret_assignment_ranges(
    text: &str,
    ranges: &mut Vec<RedactionRange>,
    url_spans: &[UrlSpan],
) {
    let lower = text.to_ascii_lowercase();
    for marker in SECRET_MARKERS {
        let mut search_start = 0;
        while let Some(relative_start) = lower[search_start..].find(marker) {
            let marker_start = search_start + relative_start;
            let marker_end = marker_start + marker.len();
            if !is_inside_url_span(marker_start, url_spans) {
                if let Some(range) =
                    assignment_secret_range(text, marker_end, *marker == "authorization")
                {
                    ranges.push(range);
                }
            }
            search_start = marker_end;
        }
    }
}

fn assignment_secret_range(
    text: &str,
    marker_end: usize,
    authorization_marker: bool,
) -> Option<RedactionRange> {
    let mut offset = skip_ascii_whitespace(text, marker_end);
    let key_end = offset;
    offset = skip_matching_chars(text, offset, ['"', '\'']);
    let quoted_key = offset != key_end;
    offset = skip_ascii_whitespace(text, offset);

    let delimiter = text[offset..].chars().next()?;
    if delimiter != '=' && delimiter != ':' {
        return None;
    }
    offset += delimiter.len_utf8();
    offset = skip_ascii_whitespace(text, offset);

    if authorization_marker {
        if let Some(range) = authorization_scheme_secret_range(text, offset) {
            return Some(range);
        }
    } else if delimiter == ':' && !quoted_key {
        if let Some(annotation_end) = type_annotation_end(text, offset) {
            // `token: string)` names a parameter's type, not its value. A
            // typed binding still assigns one, and that literal is the secret:
            // `let token: String = "..."`.
            return typed_binding_value_range(text, annotation_end);
        }
    }
    value_secret_range(text, offset)
}

/// End of a type annotation or identifier that follows an unquoted `name:`,
/// when the text after it reads as code rather than a configuration value.
///
/// Covers parameter and field declarations across TypeScript, Rust, Python,
/// and Swift: `token: string)`, `password: Option<String>,`,
/// `secret: &SecretString)`, `credential: Optional[str] = None`,
/// `token: String?) {`. The expression must be identifier-shaped and be
/// followed by a code delimiter; a bare word that ends the line, as in the
/// YAML `password: hunter2hunter2`, stays a value and is redacted.
fn type_annotation_end(text: &str, start: usize) -> Option<usize> {
    let mut chars = text[start..].char_indices().peekable();
    // Rust references and pointers: `&str`, `&'a str`, `&mut Secret`, `*const u8`.
    while let Some((_, ch)) = chars.peek() {
        if matches!(ch, '&' | '*') {
            chars.next();
        } else {
            break;
        }
    }
    let (_, first) = *chars.peek()?;
    if !(first.is_ascii_alphabetic() || first == '_' || first == '[' || first == '(') {
        return None;
    }
    let mut depth: usize = 0;
    let mut end = text.len();
    for (relative_index, ch) in chars {
        let is_type_char = ch.is_ascii_alphanumeric()
            || matches!(ch, '_' | '.' | ':' | '?' | '!' | '\'' | '|' | '&' | '*');
        match ch {
            '<' | '[' | '(' => depth += 1,
            '>' | ']' | ')' if depth > 0 => depth -= 1,
            ',' | ' ' if depth > 0 => {}
            _ if is_type_char => {}
            _ => {
                end = start + relative_index;
                break;
            }
        }
    }
    // The bracket groups must close inside the annotation.
    if depth != 0 {
        return None;
    }
    let annotation = text[start..end].trim_end_matches(':');
    let end = start + annotation.len();
    if annotation.is_empty() {
        return None;
    }
    let rest = &text[end..];
    let after_space = rest.trim_start_matches([' ', '\t']);
    let next = after_space.chars().next();
    let delimits_code = match next {
        Some(')' | ',' | ';' | '{' | '}' | ']' | '>') => true,
        // `=` binds a value; `==` and `=>` are not bindings but are still code.
        Some('=') => true,
        Some('-') => after_space.starts_with("->"),
        _ => false,
    };
    delimits_code.then_some(end)
}

/// The assigned literal of a typed binding, `: Type = value`, if any.
fn typed_binding_value_range(text: &str, annotation_end: usize) -> Option<RedactionRange> {
    let offset = skip_ascii_whitespace(text, annotation_end);
    let rest = &text[offset..];
    if !rest.starts_with('=') || rest.starts_with("==") || rest.starts_with("=>") {
        return None;
    }
    let value_start = skip_ascii_whitespace(text, offset + 1);
    value_secret_range(text, value_start)
}

fn authorization_scheme_secret_range(text: &str, offset: usize) -> Option<RedactionRange> {
    let scheme_start = skip_matching_chars(text, offset, ['"', '\'']);
    let scheme_end = token_end(text, scheme_start);
    let scheme = text.get(scheme_start..scheme_end)?;
    if !matches_ignore_ascii_case(scheme, &["bearer", "basic", "token"]) {
        return None;
    }
    let token_start = skip_ascii_whitespace(text, scheme_end);
    value_secret_range(text, token_start)
}

fn value_secret_range(text: &str, offset: usize) -> Option<RedactionRange> {
    let start = skip_matching_chars(text, offset, ['"', '\'']);
    let end = value_end(text, start);
    (text[start..end].chars().count() >= 8).then_some(RedactionRange { start, end })
}

fn collect_url_secret_ranges(text: &str, ranges: &mut Vec<RedactionRange>) -> Vec<UrlSpan> {
    let mut spans = Vec::new();
    let mut search_start = 0;
    while let Some(url_start) = find_next_url_start(text, search_start) {
        let raw_end = url_raw_end(text, url_start);
        let url_end = trim_url_trailing_punctuation(text, url_start, raw_end);
        if url_end <= url_start {
            search_start = raw_end.max(url_start + 1);
            continue;
        }
        spans.push(UrlSpan {
            start: url_start,
            end: url_end,
        });
        collect_url_userinfo_range(text, url_start, url_end, ranges);
        collect_url_query_param_ranges(text, url_start, url_end, ranges);
        search_start = raw_end.max(url_start + 1);
    }
    spans
}

fn find_next_url_start(text: &str, start: usize) -> Option<usize> {
    let haystack = &text[start..];
    let http = find_ascii_case_insensitive(haystack, "http://");
    let https = find_ascii_case_insensitive(haystack, "https://");
    match (http, https) {
        (Some(a), Some(b)) => Some(start + a.min(b)),
        (Some(a), None) | (None, Some(a)) => Some(start + a),
        (None, None) => None,
    }
}

fn find_ascii_case_insensitive(haystack: &str, needle: &str) -> Option<usize> {
    let needle = needle.as_bytes();
    haystack
        .as_bytes()
        .windows(needle.len())
        .position(|window| window.eq_ignore_ascii_case(needle))
}

fn url_raw_end(text: &str, start: usize) -> usize {
    text[start..]
        .char_indices()
        .find_map(|(relative_index, ch)| url_delimiter(ch).then_some(start + relative_index))
        .unwrap_or(text.len())
}

fn url_delimiter(ch: char) -> bool {
    ch.is_ascii_whitespace() || matches!(ch, '"' | '\'' | '<' | '>' | '`')
}

fn trim_url_trailing_punctuation(text: &str, start: usize, mut end: usize) -> usize {
    while end > start {
        let Some(ch) = text[start..end].chars().next_back() else {
            break;
        };
        if !matches!(ch, '.' | ',' | ';' | ':' | '!' | '?' | ')' | ']' | '}') {
            break;
        }
        end -= ch.len_utf8();
    }
    end
}

fn collect_url_userinfo_range(
    text: &str,
    url_start: usize,
    url_end: usize,
    ranges: &mut Vec<RedactionRange>,
) {
    let Some(authority_start) = url_authority_start(text, url_start, url_end) else {
        return;
    };
    let authority_end = url_authority_end(text, authority_start, url_end);
    let authority = &text[authority_start..authority_end];
    if let Some(relative_at) = authority.rfind('@') {
        let at = authority_start + relative_at;
        if authority_start < at {
            ranges.push(RedactionRange {
                start: authority_start,
                end: at,
            });
        }
    }
}

fn collect_url_query_param_ranges(
    text: &str,
    url_start: usize,
    url_end: usize,
    ranges: &mut Vec<RedactionRange>,
) {
    let Some(relative_query_start) = text[url_start..url_end].find('?') else {
        return;
    };
    let query_start = url_start + relative_query_start + 1;
    let query_end = text[query_start..url_end]
        .find('#')
        .map(|relative_fragment| query_start + relative_fragment)
        .unwrap_or(url_end);
    let mut param_start = query_start;
    while param_start <= query_end {
        let param_end = text[param_start..query_end]
            .find('&')
            .map(|relative_ampersand| param_start + relative_ampersand)
            .unwrap_or(query_end);
        collect_url_query_param_range(text, param_start, param_end, ranges);
        if param_end == query_end {
            break;
        }
        param_start = param_end + 1;
    }
}

fn collect_url_query_param_range(
    text: &str,
    param_start: usize,
    param_end: usize,
    ranges: &mut Vec<RedactionRange>,
) {
    let Some(relative_equals) = text[param_start..param_end].find('=') else {
        return;
    };
    let name = &text[param_start..param_start + relative_equals];
    if url_param_is_sensitive(name) {
        ranges.push(RedactionRange {
            start: param_start + relative_equals + 1,
            end: param_end,
        });
    }
}

fn url_authority_start(text: &str, url_start: usize, url_end: usize) -> Option<usize> {
    text[url_start..url_end]
        .find("://")
        .map(|relative_scheme_end| url_start + relative_scheme_end + 3)
}

fn url_authority_end(text: &str, authority_start: usize, url_end: usize) -> usize {
    text[authority_start..url_end]
        .char_indices()
        .find_map(|(relative_index, ch)| {
            matches!(ch, '/' | '?' | '#').then_some(authority_start + relative_index)
        })
        .unwrap_or(url_end)
}

fn is_inside_url_span(index: usize, url_spans: &[UrlSpan]) -> bool {
    url_spans
        .iter()
        .any(|span| span.start <= index && index < span.end)
}

fn url_param_is_sensitive(name: &str) -> bool {
    let compact = compact_secret_name(&name.to_ascii_lowercase());
    matches!(
        compact.as_str(),
        "apikey"
            | "accesstoken"
            | "refreshtoken"
            | "idtoken"
            | "clientsecret"
            | "password"
            | "secret"
            | "token"
            | "auth"
            | "bearer"
            | "sig"
            | "signature"
            | "authorization"
            | "credential"
    ) || compact.ends_with("token")
        || compact.ends_with("secret")
        || compact.ends_with("password")
        || compact.ends_with("apikey")
        || compact.ends_with("signature")
        || compact.ends_with("credential")
}

fn compact_secret_name(lower: &str) -> String {
    lower
        .chars()
        .filter(|ch| *ch != '_' && *ch != '-')
        .collect()
}

fn collect_secret_token_ranges(text: &str, ranges: &mut Vec<RedactionRange>) {
    for pattern in SECRET_TOKEN_PATTERNS.iter() {
        for matched in pattern.find_iter(text) {
            ranges.push(RedactionRange {
                start: matched.start(),
                end: matched.end(),
            });
        }
    }
}

fn replace_ranges(text: &str, mut ranges: Vec<RedactionRange>) -> String {
    ranges.retain(|range| range.start < range.end && range.end <= text.len());
    if ranges.is_empty() {
        return text.to_string();
    }
    ranges.sort_by_key(|range| (range.start, range.end));
    let ranges = merge_ranges(ranges);

    let mut out = String::with_capacity(text.len());
    let mut last_end = 0;
    for range in ranges {
        out.push_str(&text[last_end..range.start]);
        out.push_str(REPLACEMENT);
        last_end = range.end;
    }
    out.push_str(&text[last_end..]);
    out
}

fn merge_ranges(ranges: Vec<RedactionRange>) -> Vec<RedactionRange> {
    let mut merged: Vec<RedactionRange> = Vec::new();
    for range in ranges {
        if let Some(previous) = merged.last_mut() {
            if range.start <= previous.end {
                previous.end = previous.end.max(range.end);
                continue;
            }
        }
        merged.push(range);
    }
    merged
}

fn skip_ascii_whitespace(text: &str, mut offset: usize) -> usize {
    while let Some(ch) = text[offset..].chars().next() {
        if !ch.is_ascii_whitespace() {
            break;
        }
        offset += ch.len_utf8();
    }
    offset
}

fn skip_matching_chars(text: &str, mut offset: usize, matches: [char; 2]) -> usize {
    while let Some(ch) = text[offset..].chars().next() {
        if !matches.contains(&ch) {
            break;
        }
        offset += ch.len_utf8();
    }
    offset
}

fn token_end(text: &str, start: usize) -> usize {
    text[start..]
        .char_indices()
        .find_map(|(relative_index, ch)| {
            (!is_secret_token_char(ch)).then_some(start + relative_index)
        })
        .unwrap_or(text.len())
}

fn value_terminator(ch: char) -> bool {
    ch.is_ascii_whitespace() || matches!(ch, '"' | '\'' | ',' | ';' | '}' | ']')
}

fn value_end(text: &str, start: usize) -> usize {
    let mut chars = text[start..].char_indices().peekable();
    while let Some((relative_index, ch)) = chars.next() {
        if value_terminator(ch) || escaped_line_break(ch, chars.peek().map(|(_, next)| *next)) {
            return start + relative_index;
        }
    }
    text.len()
}

fn escaped_line_break(ch: char, next: Option<char>) -> bool {
    ch == '\\' && matches!(next, Some('n' | 'r'))
}

fn is_secret_token_char(ch: char) -> bool {
    ch.is_ascii_alphanumeric() || ch == '-' || ch == '_'
}

fn matches_ignore_ascii_case(value: &str, choices: &[&str]) -> bool {
    choices
        .iter()
        .any(|choice| value.eq_ignore_ascii_case(choice))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn redacts_assignment_and_authorization_values() {
        let dirty = [
            "FIREWORKS_API_KEY=fireworks-dotenv-secret",
            "x-api-key: provider-secret-key",
            "Authorization: Bearer provider-secret-key",
        ]
        .join("\n");

        let clean = redact_secret_values(&dirty);

        assert!(clean.contains("FIREWORKS_API_KEY=[redacted]"));
        assert!(clean.contains("x-api-key: [redacted]"));
        assert!(clean.contains("Authorization: Bearer [redacted]"));
        assert!(!clean.contains("fireworks-dotenv-secret"));
        assert!(!clean.contains("provider-secret-key"));
    }

    #[test]
    fn escaped_newline_does_not_hide_following_authorization_value() {
        let dirty =
            "FIREWORKS_API_KEY=fireworks-dotenv-secret\\nAuthorization: Bearer provider-secret-key";

        let clean = redact_secret_values(dirty);

        assert!(clean.contains("FIREWORKS_API_KEY=[redacted]\\nAuthorization: Bearer [redacted]"));
        assert!(!clean.contains("fireworks-dotenv-secret"));
        assert!(!clean.contains("provider-secret-key"));
    }

    #[test]
    fn preserves_quoted_authorization_header_boundary() {
        let dirty = "curl -H 'Authorization: Bearer provider-secret-key'";

        let clean = redact_secret_values(dirty);

        assert!(clean.contains("'Authorization: Bearer [redacted]'"));
        assert!(!clean.contains("provider-secret-key"));
    }

    #[test]
    fn redacts_json_authorization_header_values() {
        let dirty = r#"{"Authorization":"Basic provider-json-basic-secret","authorization":"Bearer provider-json-bearer-secret"}"#;

        let clean = redact_secret_values(dirty);

        assert!(clean.contains(r#""Authorization":"Basic [redacted]""#));
        assert!(clean.contains(r#""authorization":"Bearer [redacted]""#));
        assert!(!clean.contains("provider-json-basic-secret"));
        assert!(!clean.contains("provider-json-bearer-secret"));
    }

    #[test]
    fn redacts_json_secret_fields() {
        let dirty = r#"{"api_key": "sk-test-secret-123456", "model": "qwen"}"#;

        let clean = redact_secret_values(dirty);

        assert!(clean.contains(r#""api_key": "[redacted]""#));
        assert!(clean.contains(r#""model": "qwen""#));
        assert!(!clean.contains("sk-test-secret-123456"));
    }

    #[test]
    fn redacts_catalog_token_shapes_beyond_bare_prefixes() {
        // Sourced from the shared canonical catalog, standalone-token detection
        // now covers JWTs, PEM private-key blocks, and npm tokens — shapes the
        // former hand-maintained prefix list did not carry. No keyword/assignment
        // context here, so only the token arm can catch these.
        let jwt = "log line eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NSJ9.abcdef_signature done";
        let clean = redact_secrets_in_text(jwt);
        assert!(clean.contains("[redacted]"), "jwt not redacted: {clean}");
        assert!(!clean.contains("eyJzdWIiOiIxMjM0NSJ9"));

        let npm = "publish with npm_abcdefghijklmnopqrstuvwxyz0123456789 now";
        let clean = redact_secrets_in_text(npm);
        assert!(
            clean.contains("with [redacted] now"),
            "npm token not redacted: {clean}"
        );

        let pem = "key:\n-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXk\n-----END OPENSSH PRIVATE KEY-----";
        let clean = redact_secrets_in_text(pem);
        assert!(
            !clean.contains("b3BlbnNzaC1rZXk"),
            "pem body not redacted: {clean}"
        );
    }

    #[test]
    fn redacts_standalone_known_secret_tokens() {
        let dirty = "token=(sk-test-secret-123456), ok";

        let clean = redact_secrets_in_text(dirty);

        assert!(clean.contains("token=[redacted]"));
        assert!(!clean.contains("sk-test-secret-123456"));
    }

    #[test]
    fn redacts_inline_secret_assignments_inside_commands() {
        let dirty = r#"printf 'OPENAI_API_KEY=sk-test-secret-123456\nsafe=value'"#;

        let clean = redact_secrets_in_text(dirty);

        assert!(clean.contains("OPENAI_API_KEY=[redacted]\\nsafe=value"));
        assert!(!clean.contains("sk-test-secret-123456"));
    }

    #[test]
    fn redacts_url_userinfo() {
        let dirty = "fetch https://agent:super-secret@example.test/v1/models";

        let clean = redact_secrets_in_text(dirty);

        assert_eq!(clean, "fetch https://[redacted]@example.test/v1/models");
        assert!(!clean.contains("agent:super-secret"));
    }

    #[test]
    fn redacts_sensitive_url_query_params() {
        let dirty = "https://api.example.test/v1?access_token=token-123&client_secret=client-123&api_key=key-123&sig=abc&page=2";

        let clean = redact_secrets_in_text(dirty);

        assert_eq!(
            clean,
            "https://api.example.test/v1?access_token=[redacted]&client_secret=[redacted]&api_key=[redacted]&sig=[redacted]&page=2"
        );
        assert!(!clean.contains("token-123"));
        assert!(!clean.contains("client-123"));
        assert!(!clean.contains("key-123"));
        assert!(!clean.contains("sig=abc"));
    }

    #[test]
    fn redacts_url_secrets_with_fragment_and_trailing_punctuation() {
        let dirty =
            "Open HTTPS://agent:secret@example.test/cb?client_secret=raw-secret&state=ok#done).";

        let clean = redact_secrets_in_text(dirty);

        assert_eq!(
            clean,
            "Open HTTPS://[redacted]@example.test/cb?client_secret=[redacted]&state=ok#done)."
        );
        assert!(!clean.contains("agent:secret"));
        assert!(!clean.contains("raw-secret"));
    }

    #[test]
    fn leaves_safe_urls_unchanged() {
        let clean = [
            "Visit https://api.example.test/v1?cursor=abc&page=2.",
            "Then open http://localhost:4175/sessions?project=demo",
        ]
        .join("\n");

        assert_eq!(redact_secrets_in_text(&clean), clean);
    }

    #[test]
    fn leaves_typed_parameters_and_fields_unchanged() {
        // A type annotation or identifier after `token:` is code, not a
        // credential value (bc#9209). One line per language the class covers.
        let code = [
            "async function api(pathname: string, token: string): Promise<unknown> {",
            "fn connect(password: Option<String>, secret: &SecretString) -> Result<()> {",
            "struct Login { token: Arc<Mutex<TokenStore>>, credential: CredentialRef }",
            "def login(password: Optional[str], credential: Credentials) -> None:",
            "func sign(secret: SecretString, token: String?) {",
            "request({ token: sessionToken, retries: 3 })",
        ]
        .join("\n");

        assert_eq!(redact_secret_values(&code), code);
    }

    #[test]
    fn still_redacts_values_bound_or_assigned_after_a_secret_name() {
        let dirty = [
            "let token: String = \"typed-binding-secret-1\";",
            "const password: string = 'typed-binding-secret-2';",
            "api_token: yaml-plain-secret-3",
            "password: hunter2hunter2",
            "request({ token: \"object-literal-secret-4\" })",
        ]
        .join("\n");

        let clean = redact_secret_values(&dirty);

        assert!(
            clean.contains("let token: String = \"[redacted]\";"),
            "{clean}"
        );
        assert!(
            clean.contains("const password: string = '[redacted]';"),
            "{clean}"
        );
        assert!(clean.contains("api_token: [redacted]"), "{clean}");
        assert!(clean.contains("password: [redacted]"), "{clean}");
        assert!(clean.contains("token: \"[redacted]\""), "{clean}");
        for leaked in [
            "typed-binding-secret-1",
            "typed-binding-secret-2",
            "yaml-plain-secret-3",
            "hunter2hunter2",
            "object-literal-secret-4",
        ] {
            assert!(!clean.contains(leaked), "{leaked} leaked: {clean}");
        }
    }

    #[test]
    fn redacts_known_secret_tokens_without_redacting_safe_mentions() {
        let dirty = [
            "using sk-or-abcdefghijklmnopqrstuvwxyz for request",
            "Set FIREWORKS_API_KEY in your environment",
            "checkout sk-feature-branch",
        ]
        .join("\n");

        let clean = redact_secret_values(&dirty);

        assert!(clean.contains("using [redacted] for request"));
        assert!(clean.contains("Set FIREWORKS_API_KEY in your environment"));
        assert!(clean.contains("checkout sk-feature-branch"));
    }
}
